defmodule OpsCenter.Monitoring.Rules.HaproxyRogueInstance do
  @moduledoc """
  Notify when more than one HAProxy master process is running on a host.

  Source: Fusebox RPC (pgrep count on the Fusebox BEAM node). B-070.

  ## The failure mode

  On 2026-06-02, a manual `haproxy -sf … -f /etc/haproxy/haproxy.cfg` run
  during a recovery incident started a second HAProxy process alongside the
  systemd-managed one. Both bound `:80`/`:443` via `SO_REUSEPORT` so the
  kernel load-balanced across them. The rogue process held a frozen, stale
  config: roughly half of external requests returned 503 while the healthy
  systemd worker served the rest — making the fault intermittent and hard
  to spot. It outlived the incident by ~2h and caused the 2026-06-03 503s.

  ## Detection

  Via Fusebox RPC, reads `ps` and counts the TENANT-edge haproxy masters: a
  master is a haproxy process whose parent is not itself a haproxy process
  (workers are children of their master; masters are children of systemd, or
  of a shell/init when rogue) AND whose cmdline loads the tenant config
  `/etc/haproxy/haproxy.cfg`. A count > 1 means a rogue instance of the tenant
  edge is live.

  The tenant-config filter (B-601) excludes **sidecar haproxy instances** that
  run their own config + ports — e.g. `pg-replica-proxy` on
  `/etc/haproxy/pg-replica-proxy.cfg` (`:6433`), or a future `db-proxy`. Before
  B-601 the count was every haproxy master on the host, so pg-replica-proxy
  fired a permanent false 'rogue' on all three hosts — and the alert
  recommended killing it, which would have broken the B-596 read-replica path
  (2026-07-14 exampleapp incident). A manual bare-`haproxy -sf … -f
  /etc/haproxy/haproxy.cfg` rogue still carries the tenant config, so it is
  still caught.

  HAProxy's master-worker model means the tenant master count is always 1
  under normal operation — including during reloads, when old worker
  generations (which carry the master socket path in their cmdline) may
  linger for hours draining long-lived connections.

  ## Scope

  Per-host. `scope_key` is the server name.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Killing an unmanaged process is a security judgement."}

  @rpc_timeout_ms 5_000

  @impl true
  def runbook_path, do: "haproxy-rogue-instance.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "Run `pgrep -a haproxy` on the host to identify the rogue process. " <>
      "Kill any haproxy process not managed by systemd (check PIDs against " <>
      "`systemctl show haproxy --property=MainPID`). Use `systemctl reload haproxy` " <>
      "for config reloads — never a bare `haproxy -sf …`. " <>
      "See docs/playbook/04-network.md N8 for the single-instance contract."
  end

  @impl true
  def evaluate do
    Enum.flat_map(FirecrackerManager.configured_servers(), &check_server/1)
  rescue
    _ -> []
  end

  defp check_server(server) do
    case haproxy_master_count(server) do
      {:ok, count} when count > 1 ->
        Logger.warning("HaproxyRogueInstance: #{count} haproxy master processes on #{server}")

        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: server,
            severity: :warning,
            message: "#{count} HAProxy master processes on #{server} — one is a rogue (expected 1)",
            metadata: %{
              "server" => server,
              "haproxy_master_count" => count
            }
          }
        ]

      {:ok, _count} ->
        []

      {:error, reason} ->
        Logger.debug("HaproxyRogueInstance: could not check #{server}: #{inspect(reason)}")
        []
    end
  end

  # The canonical tenant-edge config. Only haproxy masters loading THIS config
  # are the tenant edge; sidecar haproxy services (pg-replica-proxy on
  # /etc/haproxy/pg-replica-proxy.cfg, a future db-proxy, …) run their own
  # config + ports and must not count (B-601).
  @tenant_config "/etc/haproxy/haproxy.cfg"

  # `ps` fields: pid, ppid, full args (`=` suppresses headers). `-C haproxy`
  # selects by command name; exits 1 (no match) → empty output → count 0.
  @ps_args ["-o", "pid=,ppid=,args=", "-C", "haproxy"]

  @doc false
  # Pure: given `ps -o pid=,ppid=,args= -C haproxy` output, count the TENANT
  # edge masters. A master's PPID is not itself a haproxy PID (workers are
  # children of their master); "tenant edge" = the cmdline loads
  # `#{@tenant_config}` (excludes sidecar haproxy instances). Expected 1;
  # > 1 = a rogue. Public for tests.
  @spec count_tenant_masters(String.t()) :: non_neg_integer()
  def count_tenant_masters(ps_output) do
    rows =
      ps_output
      |> String.split("\n", trim: true)
      |> Enum.map(&parse_ps_row/1)
      |> Enum.reject(&is_nil/1)

    haproxy_pids = MapSet.new(rows, & &1.pid)

    Enum.count(rows, fn %{ppid: ppid, args: args} ->
      not MapSet.member?(haproxy_pids, ppid) and String.contains?(args, @tenant_config)
    end)
  end

  defp parse_ps_row(line) do
    case line |> String.trim() |> String.split(~r/\s+/, parts: 3) do
      [pid, ppid, args] -> %{pid: pid, ppid: ppid, args: args}
      _ -> nil
    end
  end

  defp haproxy_master_count(server) do
    node = FirecrackerManager.fusebox_node(server)

    case :rpc.call(
           node,
           System,
           :cmd,
           ["ps", @ps_args, [stderr_to_stdout: true]],
           @rpc_timeout_ms
         ) do
      {output, exit_code} when exit_code in [0, 1] ->
        {:ok, count_tenant_masters(output)}

      # `:rpc.call` returns `{:badrpc, reason}` (node down / timeout) — match it
      # BEFORE the generic 2-tuple catch-all below, which would otherwise swallow
      # it and mislabel an RPC failure as `{:ps_failed, :badrpc}`.
      {:badrpc, reason} ->
        {:error, {:rpc_failed, reason}}

      {output, _exit} ->
        {:error, {:ps_failed, output}}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end
end

defmodule OpsCenter.Monitoring.Rules.VictoriaLogsDown do
  @moduledoc """
  B-114: **VictoriaLogs is not serving on a host — the log pipeline is
  silently dropping everything.**

  On 2026-06-08, VictoriaLogs on an old host was down/refusing for hours
  (`%Req.TransportError{reason: :econnrefused}` once a minute in the
  fusebox journal). Every log line shipped from that host's fusebox — and
  the VMs forwarding through it — was dropped, and the gap materially hurt
  incident diagnosis (no in-VM app logs). **No alert fired** — log-pipeline
  liveness wasn't monitored. This is the FalcoSilent (S8) lesson: the
  watcher needs a watcher.

  VictoriaLogs binds `fc_bridge_ip:9428` on each host (B-043). This rule
  RPCs each fusebox node and checks whether anything is listening on
  `:9428` (the `HaproxyRogueInstance` RPC-probe pattern, B-070). A
  reachable host with **nothing listening on 9428** is the exact
  `econnrefused` symptom → fire.

  ## Quiet by construction

    * `:badrpc` / node unreachable → quiet. A down fusebox node is
      `FuseboxPeerUnreachable`'s signal; firing here too would double-page
      for one root cause.
    * Listener present → quiet (serving).

  Scope: per host (`scope_key: server`). Ships in `:shadow` until
  2026-06-15; flip to `:notify` after a clean week.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :converger,
      action: nil,
      note: "victorialogs.service is a declared host_unit: Convergers.ManagedUnit restarts it."
    }

  @rpc_timeout_ms 5_000
  @port 9428
  # B-3079: :9428 is the insert-only frontend (victorialogs-insert.service),
  # :9429 the authenticated store (victorialogs.service). Either one missing
  # breaks the pipeline, so both are checked.
  @ports [@port, 9429]

  # Count listening TCP sockets on a port. `ss -H -ltn 'sport = :9428'`
  # prints one line per listener; none → VictoriaLogs isn't serving.
  defp listen_script(port), do: "ss -H -ltn 'sport = :#{port}' | wc -l"

  @impl true
  def runbook_path, do: "victoria-logs-down.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: nil

  @impl true
  def shadow_until, do: ~U[2026-06-15 00:00:00Z]

  @impl true
  def remediation_hint do
    "VictoriaLogs is not listening on :#{@port} on the host — logs are being " <>
      "dropped. `systemctl status victorialogs victorialogs-insert` on the host; restart the one that is down; check " <>
      "for an OOM-kill under load. Runbook: victoria-logs-down.md."
  end

  @impl true
  def evaluate do
    Enum.flat_map(FirecrackerManager.configured_servers(), fn server ->
      Enum.flat_map(@ports, &check_server(server, &1))
    end)
  rescue
    _ -> []
  end

  # B-3079: scope key stays the bare server for :9428 (the alert identity that
  # predates the split), `server:9429` for the store.
  defp scope_key(server, @port), do: server
  defp scope_key(server, port), do: "#{server}:#{port}"

  defp what(@port), do: "log ingestion is dropping (B-114)"
  defp what(_store), do: "the log store is down: ingest queues, every log read fails (B-3079)"

  defp check_server(server, port) do
    case listener_count(server, port) do
      {:ok, 0} ->
        Logger.warning("VictoriaLogsDown: nothing listening on :#{port} on #{server}")

        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: scope_key(server, port),
            severity: :warning,
            message: "VictoriaLogs not listening on :#{port} on #{server} — #{what(port)}",
            metadata: %{
              "server" => server,
              "port" => port,
              "recommended_action" =>
                "systemctl status victorialogs victorialogs-insert on #{server}; restart the down one and check for " <>
                  "an OOM-kill under load. See runbook victoria-logs-down.md."
            }
          }
        ]

      {:ok, _present} ->
        []

      {:error, reason} ->
        # Node unreachable / RPC failure is FuseboxPeerUnreachable's signal,
        # not ours — stay quiet to avoid double-paging.
        Logger.debug("VictoriaLogsDown: could not probe #{server}: #{inspect(reason)}")
        []
    end
  end

  defp listener_count(server, port) do
    node = FirecrackerManager.fusebox_node(server)

    case :rpc.call(
           node,
           System,
           :cmd,
           ["sh", ["-c", listen_script(port)], [stderr_to_stdout: true]],
           @rpc_timeout_ms
         ) do
      # :badrpc is also a 2-tuple, so it must precede the generic
      # {output, exit} clause that would otherwise shadow it.
      {:badrpc, reason} ->
        {:error, {:rpc_failed, reason}}

      {output, 0} ->
        case output |> String.trim() |> Integer.parse() do
          {n, _} -> {:ok, n}
          :error -> {:error, {:unparsable, output}}
        end

      {output, _exit} ->
        {:error, {:ss_failed, output}}
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end
end

defmodule OpsCenter.Monitoring.Rules.FuseboxRestartStorm do
  @moduledoc """
  B-101: **fusebox is restarting in a loop** — detect a control-plane daemon
  restart storm in one monitoring tick, not by user-reported 500s.

  ## Why this exists

  On 2026-06-06 a fusebox self-deploy landed on an already-saturated host and
  ignited a self-amplifying restart loop ([[B-097]]): the fire-and-forget
  primary restart couldn't be verified under load, so the reconciler re-issued
  the deploy → another `systemd-run … restart fusebox` → **~13 restarts in
  10 min**. Each restart blanked ops-center's RPC view of fusebox (→ "fusebox
  down") and dragged build-agent down with it, and the CPU starvation tipped
  the Patroni 2-node Raft into a self-demote → ~13s read-only DB window →
  ops-center 500s ([[B-098]]).

  The whole cascade was **silent** until a human noticed the downstream 500s.
  `HAProxyDown` / `BuildAgentDown` fired as *downstream* noise, but nothing
  named the actual fault. A control-plane daemon restart storm is one of the
  most diagnostic early signals there is, and it is trivially observable —
  there just was no rule for it.

  ## Detection

  Per host, count fusebox (re)starts in a short window via the same Fusebox
  RPC channel `HaproxyRogueInstance` uses (`:rpc.call(node, System, :cmd,
  …)`). We count `Started fusebox.service` lines in the unit journal over the
  last #{10} minutes:

      journalctl -u fusebox.service --since '10 min ago' --no-pager | grep -c Started

  `journalctl -u fusebox.service` is scoped to the unit, so every matched line
  is a genuine (re)start. We deliberately do **not** use `systemctl show
  --property=NRestarts`: an explicit `systemctl restart` (which is exactly what
  the self-deploy issues via `systemd-run`) is a stop+start that does *not*
  bump `NRestarts` — only `Restart=`-policy auto-restarts do. The journal start
  count catches every cause.

  ## Severity / routing

  - `> #{2}` starts in the window → fire (a normal self-deploy is exactly one
    restart; a deploy + a config reload is two; **≥3 is abnormal**).
  - `severity: :warning` at the fire threshold, escalating to `:critical` at
    `≥ #{5}` starts (the genuine storm rate) so a fast loop is visually distinct
    in the operator payload and history.

  Routes `:notify` (the framework routes one tier per rule; the rate escalation
  rides on `severity`, see [[B-070]]'s `HaproxyRogueInstance` shape). Ships in
  shadow until #{"2026-06-13"}, then `:notify`.

  ## :unknown stays quiet (no double-page)

  If the RPC fails — fusebox is down or mid-restart (`:badrpc`), or journalctl
  errors — the host's status is `:unknown` and we emit **nothing**. An
  unreachable fusebox is `FuseboxPeerUnreachable`'s job; we must not double-page
  during the very restart window this rule exists to name (same discipline as
  [[B-082]] `BuildAgentDown`).

  ## Scope

  Per-host. One finding per server, `scope_key` is the server name.
  Cross-project — evaluated by `MonitoringTick` on the 1-minute cadence.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Control-plane host daemon looping."}

  # Count window — matches the incident's "~13 restarts in 10 min" framing.
  @window_minutes 10

  # > @fire_threshold starts in the window fires. A normal self-deploy is one
  # restart; ≥3 in 10 min is not normal operation.
  @fire_threshold 2

  # At/above this rate the loop is a genuine storm — escalate severity.
  @page_threshold 5

  @rpc_timeout_ms 5_000

  @shadow_until ~U[2026-06-13 00:00:00Z]

  @impl true
  def runbook_path, do: "fusebox-restart-storm.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: @shadow_until

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "fusebox is restarting in a loop. Identify the driver: a fusebox self-deploy " <>
      "that can't verify under load (re-deployed each tick), or an interrupted VM " <>
      "cold start feeding host load. The lever that recovered 2026-06-06: pause the " <>
      "churning project via `project_intents.paused=true` (NOT projects.status) to " <>
      "shed load so fusebox converges. See runbook fusebox-restart-storm.md (B-097/B-098/B-099)."
  end

  @impl true
  def evaluate do
    FirecrackerManager.configured_servers()
    |> Enum.map(fn server -> {server, restart_count(server)} end)
    |> Enum.flat_map(fn {server, count} -> finding(server, count) end)
  rescue
    e ->
      Logger.warning("FuseboxRestartStorm.evaluate failed: #{Exception.message(e)}")
      []
  end

  @doc """
  Pure decision core. Given a server name and its restart count over the
  window (`{:ok, n}` or `:unknown`), return at most one finding. Split from
  `evaluate/0` so it is unit-testable without a live cluster.

  `:unknown` (RPC unreachable) emits nothing — `FuseboxPeerUnreachable` owns
  that failure mode; we must not double-page during the restart window.
  """
  @spec finding(String.t(), {:ok, non_neg_integer()} | :unknown) :: [Finding.t()]
  def finding(_server, :unknown), do: []

  def finding(server, {:ok, count}) when count > @fire_threshold do
    severity = if count >= @page_threshold, do: :critical, else: :warning

    Logger.warning(
      "FuseboxRestartStorm: #{count} fusebox restarts in #{@window_minutes}m on #{server} (severity #{severity})"
    )

    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: server,
        severity: severity,
        message:
          "fusebox restarted #{count}× in #{@window_minutes}m on #{server} " <>
            "(>#{@fire_threshold}) — restart storm; control plane is flapping",
        metadata: %{
          "server" => server,
          "restart_count" => count,
          "window_minutes" => @window_minutes,
          "fire_threshold" => @fire_threshold,
          "page_threshold" => @page_threshold
        }
      }
    ]
  end

  def finding(_server, {:ok, _count}), do: []

  # Count `Started fusebox.service` events in the unit journal over the window
  # via Fusebox RPC. Returns {:ok, n} or :unknown (RPC/journalctl failure).
  @spec restart_count(String.t()) :: {:ok, non_neg_integer()} | :unknown
  defp restart_count(server) do
    node = FirecrackerManager.fusebox_node(server)
    FirecrackerManager.ensure_fusebox_cookie(node)

    cmd =
      "journalctl -u fusebox.service --since '#{@window_minutes} min ago' --no-pager 2>/dev/null " <>
        "| grep -c 'Started fusebox' || true"

    case :rpc.call(
           node,
           System,
           :cmd,
           ["sh", ["-c", cmd], [stderr_to_stdout: true]],
           @rpc_timeout_ms
         ) do
      {output, exit_code} when exit_code in [0, 1] ->
        # grep -c prints the count and exits 0 (>=1) or 1 (0 matches);
        # `|| true` keeps the pipeline exit at 0. Parse the numeric line.
        case output |> String.trim() |> Integer.parse() do
          {n, _} -> {:ok, n}
          :error -> :unknown
        end

      _badrpc_or_error ->
        :unknown
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end
end

defmodule OpsCenter.Monitoring.AlertManager do
  @moduledoc """
  GenServer that receives findings from the monitoring rules, dedupes
  them against active alerts, and dispatches to Discord.

  ## Responsibilities

    * Receive findings via `submit_findings/1` or from `MonitoringTick`
    * Diff against active `Alert` rows
    * Upsert new findings, resolve stale alerts
    * Route to Discord with cooldown logic

  ## Leader election

  Only the leader node evaluates and dispatches. Standby nodes keep
  their `SliWindow` warm but do not call `Monitoring.dispatch/1`.
  See `Monitoring.LeaderElection`.

  ## SLI recording

  This module does NOT record telemetry into SliWindow — that is
  handled by `Monitoring.TelemetryHandler` on every node. This avoids
  double-counting: TelemetryHandler calls `SliWindow.record/3` once per
  local event, and the leader-only `AlertManager` only handles finding
  dispatch.
  """

  use GenServer

  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.LeaderElection

  require Logger

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Submit a batch of findings for dispatch. Can be called from any node — the
  findings are routed TO the leader, which processes them.

  B-1425: this used to cast to the LOCAL AlertManager and rely on the
  handler's leader check, which meant "can be called from any node" was only
  true on the leader. Everywhere else the findings were silently discarded.
  That was survivable while Oban cron ran solely on the leader; B-831 made any
  node dequeue, so a daily job became a coin flip on whether its output
  existed. Observed 2026-09-08: `DependencyFreshnessCheck` logged "submitting
  11 finding(s)" from a non-leader node and produced zero alerts.

  Routes explicitly to the leader node's process. If no leader can be
  determined we fall back to a local cast, which still gates correctly — a
  cluster with no reachable leader has nothing better to offer.
  """
  @spec submit_findings([Monitoring.Finding.t()]) :: :ok
  def submit_findings([]), do: :ok

  def submit_findings(findings) do
    case LeaderElection.leader_node() do
      nil ->
        Logger.warning("AlertManager: no leader node resolvable — casting #{length(findings)} finding(s) locally")

        GenServer.cast(__MODULE__, {:findings, findings})

      leader ->
        GenServer.cast({__MODULE__, leader}, {:findings, findings})
    end
  end

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(OpsCenter.PubSub, "monitoring:leader")

    is_leader = LeaderElection.leader?()

    {:ok, %{leader?: is_leader}}
  end

  @impl true
  def handle_info({:leader_changed, node_name}, state) do
    is_leader = node_name == node()

    if is_leader and not state.leader? do
      Logger.info("AlertManager: promoted to leader on #{node()}")
      OpsCenter.Monitoring.SliWindow.rehydrate()
    end

    if not is_leader and state.leader? do
      Logger.info("AlertManager: stepped down from leader on #{node()}")
    end

    {:noreply, %{state | leader?: is_leader}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def handle_cast({:findings, findings}, state) do
    # B-491: gate on the LIVE leader (Oban peer), not the broadcast-derived
    # `state.leader?` flag. Findings are cast from the dispatch path on the
    # Oban-leader node; that node MUST process them even if its cached flag
    # hasn't caught up to a leadership change (the ≤5s poll lag), and a node
    # that is NOT the Oban leader must NOT — otherwise a divergence between the
    # cron's leader and this flag silently drops every finding.
    if LeaderElection.leader?() do
      # dispatch_findings/1 (not dispatch/1) for out-of-band submissions (e.g.
      # watchdog) so we don't resolve alerts that were never evaluated.
      Monitoring.dispatch_findings(findings)
    else
      # B-1425: never drop silently. submit_findings/1 now routes to the leader,
      # so arriving here means leadership moved between the send and the
      # receive — rare, but previously indistinguishable from "the feature is
      # switched off", which is exactly how a whole day of dependency findings
      # went missing with nothing in the logs to say so.
      Logger.warning(
        "AlertManager: dropped #{length(findings)} finding(s) — not the leader " <>
          "(leadership moved in flight; findings are re-submitted on the next run)"
      )
    end

    {:noreply, state}
  end
end

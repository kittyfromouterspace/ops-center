defmodule OpsCenter.Monitoring.DispatchWatchdog do
  @moduledoc """
  Deadman for the alert-dispatch path itself (B-447).

  Reads `MonitoringDispatchState` — the row `MonitoringTick` upserts after a
  full evaluate+dispatch completes. If no dispatch has been recorded anywhere in
  the cluster for 10 minutes, it emits a `monitoring_dispatch_stale` finding
  directly to `AlertManager` (mirroring `ReconcilerWatchdog`), and resolves it
  when dispatch resumes.

  ## Why (2026-07-02)

  MonitoringTick was silently dead for a week: a hanging rule wedged
  every leader-executed tick, standby ticks completed as no-ops, so
  Oban's `completed` counts looked healthy while zero alerts were
  evaluated, resolved, or notified — including the very alert
  (`PoolReservationPressure`) that would have preempted the outage that
  triggered the investigation. Frozen monitoring must page, not look
  green.

  ## The clock is cluster-wide, and that is load-bearing (B-875)

  This used to key on `[:ops_center, :monitoring, :dispatched]` telemetry held
  in this GenServer's own state. `:telemetry` handlers do not cross the BEAM
  cluster, so a node's clock advanced only when the tick ran on THAT node — and
  the module documented the premise that made this sound: *only the leader
  dispatches, so only the leader's silence matters.*

  **B-831 deleted that premise.** It removed the leader gate from
  `MonitoringTick` (correctly — five of six ticks were silent no-ops), so
  whichever node dequeues now does the work. The leader's clock then advanced
  only on the ticks the leader happened to win, and a run of ~10 minutes won by
  the other node read as total silence.

  Observed 2026-08-02: CRITICAL at 07:54:13 claiming no dispatch since 07:44:04,
  while alerts were notified at 07:48:05 and resolved at 07:51:04 and 07:52:03 —
  inside the window it called blind. With two nodes dequeuing evenly that is
  roughly a daily false page. This is the deadman; it is the last signal that can
  afford to cry wolf, so it now reads a fact both nodes can see.

  ## Fate sharing

  The check runs only on the leader, so one page is raised rather than one per
  node. It shares fate with the node's ability to run timers, `AlertManager`, and
  the DB — the DB dependency is not new, since the submit/resolve decision has
  read the persisted alert since B-491. Total-death scenarios stay covered by the
  external deadman (B-118).

  A DB read failure is NOT treated as silence: "I could not ask" must never
  render as "monitoring is dead". It logs and leaves the alert exactly as it is.
  """

  use GenServer

  alias OpsCenter.Domain.MonitoringDispatchState
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.MonitoringDispatchStale

  require Logger

  @default_stale_threshold_ms 600_000
  @check_interval_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    timer = Process.send_after(self(), :check_staleness, @check_interval_ms)

    # B-875: `started_at` is the floor for a cluster that has NEVER recorded a
    # dispatch — a fresh database, or the very first boot after this shipped.
    # Without it an empty table would read as infinitely stale and page on the
    # first check. With it, a genuinely dead tick still pages, one threshold
    # after this node came up, which is the behaviour we actually want.
    {:ok, %{started_at: DateTime.utc_now(), timer: timer}}
  end

  @impl true
  def handle_info(:check_staleness, state) do
    if OpsCenter.Monitoring.LeaderElection.leader?() do
      check_staleness(state)
    end

    timer = Process.send_after(self(), :check_staleness, @check_interval_ms)
    {:noreply, %{state | timer: timer}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # B-491: key the submit/resolve decision on the PERSISTED alert, not a
  # node-local `stale?` flag. The old flag meant a freshly-promoted leader
  # (whose local `stale?` inits to `false`) would never resolve an alert a
  # previous leader raised — the page persisted after monitoring recovered
  # and had to be cleared by hand. Reading `alert_active?/1` makes both
  # branches idempotent and correct across a leader handoff, while still
  # submitting only once (not every tick) so we don't re-page.
  #
  # B-875: with the clock persisted too, a leader handoff needs no special
  # case at all. The old `{:leader_changed, _}` reset existed because a standby's
  # node-local clock was stale by construction; a shared clock is simply correct
  # on both nodes, so promotion no longer has to paper over anything — and it can
  # no longer HIDE real staleness by resetting to `now` on every handoff.
  defp check_staleness(state) do
    case last_dispatch_at(state) do
      {:ok, last_dispatch_at} ->
        evaluate_staleness(last_dispatch_at)

      {:error, reason} ->
        Logger.warning("DispatchWatchdog: could not read dispatch state, leaving the alert unchanged: #{inspect(reason)}")

        :ok
    end
  end

  defp evaluate_staleness(last_dispatch_at) do
    ms_since = DateTime.diff(DateTime.utc_now(), last_dispatch_at, :millisecond)
    threshold = stale_threshold_ms()
    active? = Monitoring.alert_active?(:monitoring_dispatch_stale)

    cond do
      ms_since > threshold and not active? ->
        finding = %Finding{
          rule_module: MonitoringDispatchStale,
          scope_key: nil,
          severity: :critical,
          message:
            "Alert dispatch has not completed for #{div(ms_since, 1000)}s (threshold #{div(threshold, 1000)}s) — " <>
              "monitoring is BLIND: no alerts are being evaluated, resolved, or notified",
          metadata: %{
            "silence_seconds" => div(ms_since, 1000),
            "last_dispatch_at" => DateTime.to_iso8601(last_dispatch_at)
          }
        }

        AlertManager.submit_findings([finding])

      ms_since <= threshold and active? ->
        Logger.info("DispatchWatchdog: dispatch resumed, resolving alert")
        Monitoring.resolve_alert_type(:monitoring_dispatch_stale)

      true ->
        :ok
    end
  end

  # Nothing recorded yet falls back to this node's start time rather than to
  # "infinitely stale" — see the note in `init/1`.
  defp last_dispatch_at(state) do
    case Ash.read_one(MonitoringDispatchState, action: :current, authorize?: false) do
      {:ok, nil} -> {:ok, state.started_at}
      {:ok, row} -> {:ok, row.dispatched_at}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp stale_threshold_ms do
    Application.get_env(:ops_center, :dispatch_stale_threshold_ms, @default_stale_threshold_ms)
  end
end

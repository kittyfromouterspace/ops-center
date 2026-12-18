defmodule OpsCenter.Monitoring.ReconcilerWatchdog do
  @moduledoc """
  Reactive watchdog for the reconciler loop.

  Subscribes to `[:ops_center, :reconciler, :decided]` telemetry events.
  If no event arrives within 5 minutes, it emits a finding directly to
  the AlertManager. When telemetry resumes, it resolves the alert.

  ## Proposal mapping

  Implements alert 3 (reconciler silent) from §2. The
  `Rules.ReconcilerSilent` rule is NOT registered in the Registry —
  this module replaces it to avoid duplicate alerts from two detection
  paths (telemetry-based watchdog vs DB-polling rule).

  ## Resolution

  Unlike registered rules (resolved by `MonitoringTick`'s full dispatch),
  this module handles both detection AND resolution via `dispatch_findings`
  and `resolve_alert_type`. The watchdog tracks a `silent?` flag: when
  telemetry resumes after a silence period, it resolves the active alert.
  """

  use GenServer

  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.AlertManager
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.ReconcilerSilent

  require Logger

  @silence_threshold_ms 300_000
  @check_interval_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :telemetry.attach(
      {__MODULE__, :reconciler_decided},
      [:ops_center, :reconciler, :decided],
      &handle_telemetry/4,
      nil
    )

    timer = Process.send_after(self(), :check_silence, @check_interval_ms)

    {:ok, %{last_decision_at: DateTime.utc_now(), timer: timer, silent?: false}}
  end

  @impl true
  def terminate(_reason, _state) do
    :telemetry.detach({__MODULE__, :reconciler_decided})
    :ok
  end

  @impl true
  def handle_info(:check_silence, state) do
    now = DateTime.utc_now()
    ms_since = DateTime.diff(now, state.last_decision_at, :millisecond)

    new_state =
      cond do
        ms_since > @silence_threshold_ms and not state.silent? ->
          finding = %Finding{
            rule_module: ReconcilerSilent,
            scope_key: nil,
            severity: :critical,
            message:
              "Reconciler loop silent for #{div(ms_since, 1000)}s (watchdog threshold #{div(@silence_threshold_ms, 1000)}s)",
            metadata: %{
              "silence_seconds" => div(ms_since, 1000),
              "last_decision_at" => DateTime.to_iso8601(state.last_decision_at)
            }
          }

          AlertManager.submit_findings([finding])
          %{state | silent?: true}

        ms_since <= @silence_threshold_ms and state.silent? ->
          Logger.info("ReconcilerWatchdog: reconciler resumed after silence, resolving alert")
          Monitoring.resolve_alert_type(:reconciler_silent)
          %{state | silent?: false}

        true ->
          state
      end

    timer = Process.send_after(self(), :check_silence, @check_interval_ms)
    {:noreply, %{new_state | timer: timer}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  defp handle_telemetry([:ops_center, :reconciler, :decided], _measurements, _metadata, _) do
    GenServer.cast(__MODULE__, :bump)
  end

  @impl true
  def handle_cast(:bump, state) do
    {:noreply, %{state | last_decision_at: DateTime.utc_now()}}
  end
end

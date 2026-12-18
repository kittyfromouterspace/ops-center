defmodule OpsCenter.Monitoring.Supervisor do
  @moduledoc """
  Supervision tree for the alert-driven monitoring system.

  ## Children

    * `Monitoring.TelemetryHandler` — attaches to `:telemetry` events
      emitted by the collector jobs and routes them to the appropriate
      agent.
    * `Monitoring.SliWindow` — ETS-backed rolling windows for SLI
      burn-rate computation.
    * `Monitoring.AlertManager` — receives findings from rules, dedupes
      against active alerts, and dispatches to Discord.
    * `Monitoring.LeaderElection` — ensures only one node runs the
      `AlertManager` evaluation logic (proposal §11.3).

  Tier 1 ships with the core supervision tree. Tier 2 adds
  `Monitoring.PublicEndpointProbe` and `Monitoring.ReconcilerWatchdog`.
  The existing `MonitoringTick` Oban worker covers dispatch for now.
  """

  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: OpsCenter.Monitoring.AgentRegistry},
      OpsCenter.Monitoring.SliWindow,
      # B-3418: last-observation state for progress-based stall rules.
      OpsCenter.Monitoring.ProgressObservation,
      OpsCenter.Monitoring.TelemetryHandler,
      OpsCenter.Monitoring.AlertManager,
      OpsCenter.Monitoring.LeaderElection,
      OpsCenter.Monitoring.PublicEndpointProbe,
      OpsCenter.Monitoring.ReconcilerWatchdog,
      # B-447: deadman for the dispatch path itself — frozen monitoring
      # must page, not look green.
      OpsCenter.Monitoring.DispatchWatchdog,
      OpsCenter.Monitoring.ReconcilerDivergenceDetector,
      OpsCenter.Security.EventHandler,
      # B-023: per-project monitoring agents under a DynamicSupervisor.
      # ProjectMonitors are started at boot and on project create/delete.
      {DynamicSupervisor, name: OpsCenter.Monitoring.ProjectMonitors, strategy: :one_for_one}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end

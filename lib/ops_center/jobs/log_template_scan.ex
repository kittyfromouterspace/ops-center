defmodule OpsCenter.Jobs.LogTemplateScan do
  @moduledoc """
  B-2483: run the Drain-style template miner over the last 15 minutes of
  logs, per service. Every 15 min, leader-only.

  Emits `:log_template` signals (facts.event `new` / `rare_burst`) through
  `Insight.LogTemplates`, which owns the store, the cooldown and the daily
  cap. Best-effort: a failed scan is logged and retried next tick.
  """

  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 850]

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    if OpsCenter.Monitoring.LeaderElection.leader?() do
      case OpsCenter.Insight.LogTemplates.scan(DateTime.utc_now()) do
        {services, emitted} ->
          if emitted > 0,
            do: Logger.info("LogTemplateScan: #{emitted} signal(s) across #{services} service(s)")

          :ok

        other ->
          Logger.warning("LogTemplateScan: unexpected result #{inspect(other)}")
          :ok
      end
    else
      :ok
    end
  rescue
    e ->
      Logger.warning("LogTemplateScan failed: #{Exception.message(e)}")
      :ok
  end
end

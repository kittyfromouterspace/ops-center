defmodule OpsCenter.Jobs.MetricAnomalyScan do
  @moduledoc """
  B-2483: scan the host metric series for sustained anomalies and emit
  `metric_anomaly` signals. Every 5 min, leader-only (like WeeklyNoiseReport —
  the scan is a reader; two leaders would only duplicate the cooldown reads).

  See `OpsCenter.Insight.MetricAnomaly` for the detector and the volume
  budget. Best-effort: a failed scan is logged and retried next tick.
  """

  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 250]

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    if OpsCenter.Monitoring.LeaderElection.leader?() do
      now = DateTime.utc_now()

      case OpsCenter.Insight.MetricAnomaly.scan(now) do
        count when is_integer(count) ->
          if count > 0, do: Logger.info("MetricAnomalyScan: emitted #{count} signal(s)")
          :ok

        other ->
          Logger.warning("MetricAnomalyScan: unexpected result #{inspect(other)}")
          :ok
      end
    else
      :ok
    end
  rescue
    e ->
      Logger.warning("MetricAnomalyScan failed: #{Exception.message(e)}")
      :ok
  end
end

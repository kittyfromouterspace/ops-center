defmodule OpsCenter.Jobs.EdgeSignalScan do
  @moduledoc """
  B-2746: read HAProxy HTTP logs for edge anomalies (scan patterns, 5xx
  bursts) and emit `security` signals. Every 10 min, leader-only. See
  `OpsCenter.Insight.EdgeSignals`.
  """

  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 550]

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    if OpsCenter.Monitoring.LeaderElection.leader?() do
      count = OpsCenter.Insight.EdgeSignals.scan(DateTime.utc_now())
      if count > 0, do: Logger.info("EdgeSignalScan: emitted #{count} signal(s)")
      :ok
    else
      :ok
    end
  rescue
    e ->
      Logger.warning("EdgeSignalScan failed: #{Exception.message(e)}")
      :ok
  end
end

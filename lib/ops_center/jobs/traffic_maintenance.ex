defmodule OpsCenter.Jobs.TrafficMaintenance do
  @moduledoc """
  B-3237/B-3239: hourly upkeep of the traffic rollup tables (and, B-3252, of
  the private `app_metrics` table) — create
  partitions ahead, fold 5-minute → hourly → daily, drop partitions past
  retention, prune hashed visitor ids (see `OpsCenter.Traffic.run_maintenance/1`).

  Runs at :07, after the :00 and :05 rollup passes have closed the previous
  hour. A non-empty DEFAULT partition (a partition was missing when rows
  arrived) is logged as a warning: the rows are safe there, but the next
  partition covering that range cannot be created until they are moved.
  """

  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 1_800]

  require Logger

  @impl Oban.Worker
  # No leadership check: Cron inserts the job once and `unique` dedupes, but
  # any node may execute it. A `leader?()` gate here made most hourly passes
  # no-ops (a 12 ms "completed" on the follower), so hourly/daily traffic
  # folds and the app-metrics daily fold went stale (2026-11-29).
  def perform(_job), do: run()

  defp run do
    result = OpsCenter.Traffic.run_maintenance(DateTime.utc_now())

    failed_folds = for {grain, at, {:error, reason}} <- result.folds, do: {grain, at, reason}

    if result.partition_errors != [] or failed_folds != [] do
      Logger.warning(
        "TrafficMaintenance: partition_errors=#{inspect(result.partition_errors)} folds=#{inspect(failed_folds)}"
      )
    end

    for {table, n} <- result.default_rows, n > 0 do
      Logger.warning("TrafficMaintenance: #{n} row(s) in #{table}_default — a partition was missing")
    end

    if result.dropped != [],
      do: Logger.info("TrafficMaintenance: dropped #{Enum.join(result.dropped, ", ")}")

    # B-3252: the private app-metrics table shares this hourly upkeep
    # (partitions ahead, 35-day retention).
    case OpsCenter.AppMetrics.maintain(DateTime.utc_now()) do
      [] ->
        :ok

      dropped ->
        Logger.info("TrafficMaintenance: dropped app_metrics #{Enum.join(dropped, ", ")}")
    end

    :ok
  end
end

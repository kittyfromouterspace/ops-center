defmodule OpsCenter.Jobs.CollectBuildTimings do
  @moduledoc """
  B-2321: copy finished builds' step timings from `build_queue` into the
  shared `step_timings` series, every 5 minutes.

  The first run on an empty table backfills the whole 90-day retention
  window. Writes are idempotent, so overlapping runs are harmless. See
  `OpsCenter.StepTimings` for why this reads finished rows instead of
  hooking the build-queue endpoints.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    n = OpsCenter.StepTimings.collect_new_builds()
    if n > 0, do: Logger.info("CollectBuildTimings: recorded #{n} build step timings")
    :ok
  end
end

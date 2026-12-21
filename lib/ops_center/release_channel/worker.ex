defmodule OpsCenter.ReleaseChannel.Worker do
  @moduledoc """
  B-4874: every 2 minutes, looks for a new signed platform release (at most
  hourly, `Poller.maybe_check/1`) and moves the open one a step
  (`Rollout.tick/1`). Idle when the channel is off: one row read.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 90, states: [:available, :scheduled, :executing]]

  require Logger

  @impl Oban.Worker
  def perform(_job) do
    now = DateTime.utc_now()
    OpsCenter.ReleaseChannel.Poller.maybe_check(now)

    case OpsCenter.ReleaseChannel.Rollout.tick(now) do
      :idle -> :ok
      candidate -> Logger.info("ReleaseChannel tick #{candidate.version}: #{candidate.state}")
    end

    :ok
  end
end

defmodule OpsCenter.Environments.GoLiveWorker do
  @moduledoc """
  B-5261: every minute, applies go-live / add-test proposals a person approved
  (`GoLive.apply_approved/0`), and B-5262 promotes to live
  (`Promote.apply_approved/0`). Idle when there are none: two queries.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 50, states: [:available, :scheduled, :executing]]

  @impl Oban.Worker
  def perform(_job) do
    :ok = OpsCenter.Environments.GoLive.apply_approved()
    OpsCenter.Environments.Promote.apply_approved()
  end
end

defmodule OpsCenter.Environments.RefreshWorker do
  @moduledoc """
  B-5264: every minute, runs refreshes of test from live that a person
  approved (`Refresh.apply_approved/1`). Its own worker: a refresh dumps
  and loads a database and can take minutes, and must not hold up go-live
  and promote. Unique, so two refreshes never overlap.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: :infinity, states: [:available, :scheduled, :executing]]

  @impl Oban.Worker
  def perform(_job), do: OpsCenter.Environments.Refresh.apply_approved()
end

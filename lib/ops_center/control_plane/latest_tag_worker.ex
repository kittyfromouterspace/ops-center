defmodule OpsCenter.ControlPlane.LatestTagWorker do
  @moduledoc """
  B-5140: every 2 minutes, polls the projects that follow `latest` for a
  newer release tag and applies tags a person approved (`LatestTag.run/0`).
  Idle when no project follows `latest`: one query.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 90, states: [:available, :scheduled, :executing]]

  @impl Oban.Worker
  def perform(_job), do: OpsCenter.ControlPlane.LatestTag.run()
end

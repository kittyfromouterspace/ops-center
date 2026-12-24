defmodule OpsCenter.Jobs.CronFileSync do
  @moduledoc """
  B-43: syncs one project's `.opscenter/cron.yml` (from its desired version's
  artifact) into its file-managed crons. Enqueued when the project's
  `desired_version` changes; one job per project at a time, and the sync
  itself is idempotent, so a duplicate or retried job is harmless.
  """

  use Oban.Worker,
    queue: :crons,
    max_attempts: 5,
    unique: [period: 60, keys: [:project_id], states: [:available, :scheduled, :retryable]]

  alias OpsCenter.Crons.FileSync

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => project_id}}) do
    {:ok, _report} = FileSync.sync(project_id)
    :ok
  end

  @doc "The job for one project."
  def job(project_id), do: new(%{"project_id" => project_id})
end

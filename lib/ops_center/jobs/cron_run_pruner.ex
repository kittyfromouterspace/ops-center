defmodule OpsCenter.Jobs.CronRunPruner do
  @moduledoc "B-21: `CronRun` retention, 30 days (owner decision 2026-12-23). Output lives in the logs."

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Domain.CronRun

  require Ash.Query
  require Logger

  @retention_days 30

  @impl Oban.Worker
  def perform(_job) do
    cutoff = DateTime.shift(DateTime.utc_now(), day: -@retention_days)

    %Ash.BulkResult{} =
      result =
      CronRun
      |> Ash.Query.filter(started_at < ^cutoff)
      |> Ash.bulk_destroy(:destroy, %{},
        authorize?: false,
        strategy: [:atomic, :stream],
        return_errors?: true
      )

    if result.status != :success, do: Logger.warning("CronRunPruner: #{inspect(result.errors)}")
    :ok
  end
end

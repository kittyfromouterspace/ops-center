defmodule OpsCenter.Jobs.PrunePublicEndpointStatus do
  @moduledoc """
  Daily prune of `public_endpoint_status` rows older than 30 days.
  Runs at 4:00 AM UTC via Oban Cron.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Repo

  require Logger

  @retention_days 30

  @impl Oban.Worker
  def perform(_job) do
    {:ok, %{num_rows: count}} =
      Repo.query(
        "DELETE FROM public_endpoint_status WHERE probed_at < (now() AT TIME ZONE 'utc') - make_interval(days => $1)",
        [@retention_days]
      )

    if count > 0,
      do: Logger.info("PrunePublicEndpointStatus: pruned #{count} rows older than #{@retention_days} days")

    :ok
  end
end

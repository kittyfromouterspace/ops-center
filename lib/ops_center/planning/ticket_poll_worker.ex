defmodule OpsCenter.Planning.TicketPollWorker do
  @moduledoc """
  Periodic ticketing reconciliation (B-4730, cron every 15 min):

    * items in `sync_state: :failed` older than an hour are re-enqueued
      for an outbound push (provider outage recovery without operator
      intervention);
    * items with an external key whose `provider_updated_at` is stale
      (> 15 min) are refreshed inbound (title/body/provider_status) —
      the poll backstop for missed webhooks.

  Local/none-provider installs scan and find nothing (their items carry
  no external keys), so this is free on the default configuration.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.TicketSyncWorker
  alias OpsCenter.Ticketing.Sync

  require Ash.Query
  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    reenqueue_failed()
    refresh_stale()
    :ok
  end

  defp reenqueue_failed do
    cutoff = DateTime.shift(DateTime.utc_now(), hour: -1)

    BacklogItem
    |> Ash.Query.filter(sync_state == :failed and updated_at < ^cutoff)
    |> Ash.Query.limit(100)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, items} -> Enum.each(items, &enqueue/1)
      {:error, reason} -> Logger.warning("TicketPollWorker failed-scan: #{inspect(reason)}")
    end
  end

  defp refresh_stale do
    cutoff = DateTime.shift(DateTime.utc_now(), minute: -15)

    BacklogItem
    |> Ash.Query.filter(
      not is_nil(external_key) and
        (is_nil(provider_updated_at) or provider_updated_at < ^cutoff)
    )
    |> Ash.Query.limit(100)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, items} ->
        Enum.each(items, fn item ->
          item = Ash.load!(item, [:projects], authorize?: false)

          case Sync.refresh_from_provider(item) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning("TicketPollWorker refresh #{item.number}: #{reason |> inspect() |> String.slice(0, 200)}")
          end
        end)

      {:error, reason} ->
        Logger.warning("TicketPollWorker stale-scan: #{inspect(reason)}")
    end
  end

  defp enqueue(item) do
    %{backlog_item_id: item.id}
    |> TicketSyncWorker.new()
    |> Oban.insert()
  end
end

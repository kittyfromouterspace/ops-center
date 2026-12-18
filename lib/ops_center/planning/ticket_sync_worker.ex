defmodule OpsCenter.Planning.TicketSyncWorker do
  @moduledoc """
  Pushes one backlog item (and optionally one activity comment) to its
  ticketing provider (B-4730). Enqueued by `EnqueueTicketSync` after
  every backlog write and by `EnqueueTicketCommentSync` after narrative
  activities; the poll worker re-enqueues failures and refreshes
  inbound state.

  Retries with Oban backoff: a comment job that lands before the create
  job stamps `external_key` returns `{:error, :not_created}` and waits
  for the next attempt instead of dropping the comment.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 5,
    unique: [period: 60, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Ticketing.Sync

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"backlog_item_id" => id} = args}) do
    case BacklogItem.get(id, authorize?: false) do
      {:ok, item} ->
        item = Ash.load!(item, [:projects], authorize?: false)

        case args["backlog_activity_id"] do
          nil -> Sync.perform_item(item)
          activity_id -> do_comment(item, activity_id)
        end

      {:error, _} ->
        # Row gone (destroyed) — nothing to sync.
        :ok
    end
  end

  def perform(%Oban.Job{}), do: :ok

  defp do_comment(item, activity_id) do
    case Ash.get(BacklogActivity, activity_id, authorize?: false) do
      {:ok, activity} -> Sync.perform_comment(item, activity_to_map(activity))
      {:error, _} -> :ok
    end
  end

  defp activity_to_map(activity) do
    %{
      summary: activity.summary,
      action: activity.action
    }
  end
end

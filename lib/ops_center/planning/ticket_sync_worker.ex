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

  alias OpsCenter.Accounts.User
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
    case Ash.get(BacklogActivity, activity_id, load: [:actor_email], authorize?: false) do
      {:ok, activity} -> push_comment(item, activity)
      {:error, _} -> :ok
    end
  end

  defp push_comment(item, activity) do
    with {:ok, asked_email} <- email_of(activity.metadata["asked_user_id"]) do
      Sync.perform_comment(item, %{
        summary: activity.summary,
        action: activity.action,
        from: activity.actor_email,
        asked: asked_email
      })
    end
  end

  # B-83. An account that is gone is nil; a failed read is an error, so the job
  # retries instead of copying a question that names nobody.
  defp email_of(nil), do: {:ok, nil}

  defp email_of(user_id) do
    # authz: sync worker, no caller; the address was already shown on the ticket page
    with {:ok, user} <- Ash.get(User, user_id, authorize?: false, not_found_error?: false) do
      {:ok, user && user.email}
    end
  end
end

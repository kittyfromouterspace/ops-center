defmodule OpsCenter.Planning.Changes.EnqueueTicketCommentSync do
  @moduledoc """
  After a narrative backlog activity (comment/ship/supersede/defer/
  reopen/soak), enqueue a comment push to the item's ticketing provider
  (B-4730). Bookkeeping verbs (filed/updated/claimed/released/
  implemented_local) and summary-less rows never enqueue.

  The worker retries while the issue doesn't exist yet
  (`external_key` nil), so ordering against the create push is handled
  by retry, not by sequencing here.
  """

  use Ash.Resource.Change

  alias OpsCenter.Planning.TicketSyncWorker

  require Logger

  @narrative_actions [:commented, :shipped, :superseded, :deferred, :reopened, :soaking]

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, activity ->
      if activity.action in @narrative_actions and is_binary(activity.summary) and
           activity.summary != "" do
        %{backlog_item_id: activity.backlog_item_id, backlog_activity_id: activity.id}
        |> TicketSyncWorker.new()
        |> Oban.insert()
        |> case do
          {:ok, _job} -> :ok
          {:error, reason} -> Logger.warning("EnqueueTicketCommentSync: #{inspect(reason)}")
        end
      end

      {:ok, activity}
    end)
  end
end

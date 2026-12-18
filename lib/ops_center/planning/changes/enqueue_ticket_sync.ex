defmodule OpsCenter.Planning.Changes.EnqueueTicketSync do
  @moduledoc """
  After a backlog-item write, enqueue `TicketSyncWorker` so the item is
  pushed to its ticketing provider (B-4730). Mirrors `EnqueueMemorySync`:
  after_action, enqueue-only, best-effort (a failed enqueue never fails
  the write — the poll worker's failed/stale sweeps are the backstop).
  """

  use Ash.Resource.Change

  alias OpsCenter.Planning.TicketSyncWorker

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, item ->
      %{backlog_item_id: item.id}
      |> TicketSyncWorker.new()
      |> Oban.insert()
      |> case do
        {:ok, _job} ->
          :ok

        {:error, reason} ->
          Logger.warning("EnqueueTicketSync: #{item.number}: #{inspect(reason)}")
      end

      {:ok, item}
    end)
  end
end

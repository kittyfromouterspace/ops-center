defmodule OpsCenter.Planning.Changes.EnqueueTicketSync do
  @moduledoc """
  After a backlog-item write, enqueue `TicketSyncWorker` so the item is
  pushed to its ticketing provider (B-4730). Mirrors `EnqueueMemorySync`:
  after_action, enqueue-only, best-effort (a failed enqueue never fails
  the write — the poll worker's failed/stale sweeps are the backstop).

  Not for `:apply_inbound` (B-32): see `@no_push_actions`.
  """

  use Ash.Resource.Change

  alias OpsCenter.Planning.TicketSyncWorker

  require Logger

  # B-32: an inbound refresh copies what the provider already holds, so
  # pushing it back is pointless, and with a webhook it echoes forever
  # (our PUT fires issue_updated, which refreshes inbound, which pushes).
  @no_push_actions [:apply_inbound]

  @impl true
  def change(%{action: %{name: action}} = changeset, _opts, _context) when action in @no_push_actions, do: changeset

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

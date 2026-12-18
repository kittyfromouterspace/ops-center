defmodule OpsCenter.Planning.Changes.EnqueueMemorySync do
  @moduledoc """
  After a backlog write, enqueue the `BacklogMemoryWorker` so the row is
  (re)ingested into Recollect document memory (B-294). Runs in `after_action`
  so it only fires once the row is committed, and enqueues rather than ingests
  inline so the write — including an MCP `create_backlog_item` — returns fast.
  Best-effort: a failed enqueue never fails the write.
  """

  use Ash.Resource.Change

  alias OpsCenter.Planning.BacklogMemoryWorker

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, item ->
      %{backlog_item_id: item.id}
      |> BacklogMemoryWorker.new()
      |> Oban.insert()
      |> case do
        {:ok, _job} ->
          :ok

        {:error, reason} ->
          Logger.warning("EnqueueMemorySync: #{item.number}: #{inspect(reason)}")
      end

      {:ok, item}
    end)
  end
end

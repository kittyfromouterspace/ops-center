defmodule OpsCenter.Planning.Changes.EnqueueDocMemorySync do
  @moduledoc """
  After a `Planning.Document` write, enqueue `DocumentMemoryWorker` to (re)ingest
  it into Recollect document memory (B-295). after_action + async, mirroring the
  backlog memory sync. Best-effort — a failed enqueue never fails the write.
  """

  use Ash.Resource.Change

  alias OpsCenter.Planning.DocumentMemoryWorker

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, doc ->
      %{document_id: doc.id}
      |> DocumentMemoryWorker.new()
      |> Oban.insert()
      |> case do
        {:ok, _job} ->
          :ok

        {:error, reason} ->
          Logger.warning("EnqueueDocMemorySync: #{doc.path}: #{inspect(reason)}")
      end

      {:ok, doc}
    end)
  end
end

defmodule OpsCenter.Agent.Memory.DocumentSyncWorker do
  @moduledoc """
  Oban worker for scheduled document-memory syncs.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Agent.Memory.DocumentSync

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    process? = Map.get(args, "process?", true)
    summary = DocumentSync.sync_all(process?: process?)

    if summary.failed == 0 do
      :ok
    else
      {:error, {:document_sync_failed, summary.failed, summary.failures}}
    end
  end
end

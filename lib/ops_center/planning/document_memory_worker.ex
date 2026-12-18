defmodule OpsCenter.Planning.DocumentMemoryWorker do
  @moduledoc """
  Ingests a `Planning.Document` into Recollect document memory (B-295).

  Uses the **same source id `DocumentSync` uses** (`repo-path:<path>`,
  source_type `manual`, collection `ops-center-docs`) so an admin edit updates
  the existing memory entry in place rather than creating a duplicate — the
  compile-baked `DocumentSync` seed and this live path target the same document.
  That overlap is intentional and lets the compile-bake be retired later (a
  follow-up) without a memory gap.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: 60, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  alias OpsCenter.Agent.Memory
  alias OpsCenter.Agent.Memory.DocumentSync
  alias OpsCenter.Planning.Document

  @collection "ops-center-docs"
  @source_type "manual"

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"document_id" => id}}) do
    case Document.get(id, authorize?: false) do
      {:ok, doc} -> ingest(doc)
      {:error, _} -> :ok
    end
  end

  defp ingest(doc) do
    result =
      Memory.ingest_document(doc.title, doc.body || doc.title, DocumentSync.source_id(doc.path),
        collection_name: @collection,
        source_type: @source_type,
        metadata: %{"kind" => "planning-document", "path" => doc.path, "category" => doc.category}
      )

    case result do
      {:ok, _} -> :ok
      {:error, :possible_secret} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end

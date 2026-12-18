defmodule OpsCenter.Planning.BacklogMemoryWorker do
  @moduledoc """
  Ingests a `BacklogItem` into Recollect document memory (B-294).

  Enqueued by `EnqueueMemorySync` after any backlog write — including writes
  that arrive over MCP (B-291) — so the in-cluster agent's semantic search over
  the backlog is **live**, not gated on the next ops_center build. This replaces
  the compile-baked `DocAllowlist`/`DocumentSync` backlog seed (which is retired
  for ticket files in the same change). Closes B-244 / B-245.

  Async on purpose: embedding/ingestion must not run inside the write
  transaction or an MCP `create_backlog_item` would block on (and could fail on)
  the embedding provider. Idempotent via the `backlog:<number>` source id —
  Recollect dedups, returning `:unchanged` when nothing changed.
  """

  # Coalesce only against still-pending jobs for the same item: rapid edits share
  # one queued sync (which reads the latest state), but an edit after the prior
  # sync completed enqueues a fresh one (memory stays current).
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [period: 60, states: [:available, :scheduled, :executing, :retryable, :suspended]]

  alias OpsCenter.Agent.Memory
  alias OpsCenter.Planning.BacklogItem

  require Logger

  @collection "ops-center-docs"
  # Recollect only allows artifact|conversation|manual; the backlog distinction
  # rides the source_id prefix + metadata, matching DocumentSync's "manual".
  @source_type "manual"

  @doc "The Recollect source id for a backlog number — deterministic for dedup."
  def source_id(number), do: "backlog:#{number}"

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"backlog_item_id" => id}}) do
    case BacklogItem.get(id, authorize?: false) do
      {:ok, item} -> ingest(item)
      # Row gone (destroyed) — nothing to sync. Memory GC is a separate concern.
      {:error, _} -> :ok
    end
  end

  defp ingest(item) do
    title = "#{item.number} — #{item.title}"
    content = item.body || item.title || item.number

    result =
      Memory.ingest_document(title, content, source_id(item.number),
        collection_name: @collection,
        source_type: @source_type,
        metadata: %{
          "kind" => "backlog",
          "number" => item.number,
          "status" => to_string(item.status),
          "family" => item.family
        }
      )

    case result do
      {:ok, _} ->
        :ok

      # A secret-looking body slipped past (e.g. a pre-B-291 import) — don't
      # ingest it and don't retry; the write surface already rejects new ones.
      {:error, :possible_secret} ->
        Logger.warning("BacklogMemoryWorker: #{item.number} not ingested — possible secret in body")

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end
end

defmodule OpsCenter.Agent.Memory.IncidentMemoryWorker do
  @moduledoc """
  Ingests a published incident post-mortem into Recollect document memory
  (2026-12-11, phase 4 of the incident review pipeline).

  Incident write-ups are DB rows (the file archive was pruned in B-4729);
  `OpsCenter.Incidents` enqueues this worker after a publish and after a
  recurrence line is appended, and the document is (re)ingested immediately.

  Idempotent per `incident:<id>`: Recollect updates the existing document when
  the body changed (a recurrence line, a late edit) and returns `:unchanged`
  when it did not. This DB path is the only path in v1.

  The worker **reconciles** the document to the row, it does not only add:
  a row that is no longer `:published` (an agent publish reverted with
  Unpublish) has its document removed, so a retracted write-up cannot keep
  answering searches. Drafts and dismissals have no document, so the removal
  is a no-op for them.
  """

  # Coalesce rapid updates (publish then a recurrence minutes later) into one
  # queued sync — the worker reads the row's latest state. An update after the
  # prior sync completed enqueues a fresh one.
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      keys: [:incident_id],
      period: 60,
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  import Ecto.Query

  alias Ash.Error.Query.NotFound
  alias OpsCenter.Agent.Memory
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Repo
  alias Recollect.Schema.Document

  require Logger

  @collection "ops-center-docs"
  # Recollect only allows artifact|conversation|manual; the incident distinction
  # rides the source_id prefix + metadata, matching the backlog worker.
  @source_type "manual"

  @doc "The Recollect source id for an incident — deterministic for dedup."
  def source_id(id), do: "incident:#{id}"

  @doc """
  Enqueue a best-effort sync after an incident write. A failed enqueue never
  fails the review: memory is a search surface, not the source of truth.
  """
  @spec enqueue(Ecto.UUID.t() | String.t()) :: :ok
  def enqueue(id) do
    %{incident_id: id}
    |> new()
    |> Oban.insert()
    |> case do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("IncidentMemoryWorker: #{id} not enqueued: #{inspect(reason)}")
        :ok
    end
  rescue
    # Best-effort is the contract: a raise here (e.g. the DB dropping right
    # after the review committed) must never turn a landed write into a
    # reported failure whose retry then hits "already has an anchor".
    error ->
      Logger.warning("IncidentMemoryWorker: #{id} enqueue raised: #{inspect(error)}")
      :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"incident_id" => id}}) do
    case Incident.get(id, authorize?: false) do
      # Only a published write-up is a document. A draft may still be a shadow
      # review (a human has not decided), and a discarded row is not a story.
      {:ok, %Incident{status: :published} = incident} -> ingest(incident)
      {:ok, _not_published} -> forget(id)
      # Row genuinely gone: forget (a no-op if it never published). Ash wraps
      # NotFound in Ash.Error.Invalid, so match both shapes.
      {:error, %NotFound{}} -> forget(id)
      {:error, %Ash.Error.Invalid{errors: [%NotFound{} | _]}} -> forget(id)
      # Anything else is a transient read failure: retry rather than delete a
      # live document and complete `:ok` with nothing left to re-ingest.
      {:error, reason} -> {:error, reason}
    end
  end

  # Remove a retracted write-up from search, scoped to OUR collection (the
  # ingester dedupes per collection; a bare source_id delete could reach a
  # same-named document in another collection). Nothing to do when the row
  # never published. Chunks cascade on the document FK; entries that cited a
  # chunk are nilified.
  defp forget(id) do
    {count, _} =
      Repo.delete_all(
        from(d in Document,
          join: c in assoc(d, :collection),
          where:
            c.name == ^@collection and d.source_type == ^@source_type and
              d.source_id == ^source_id(id)
        )
      )

    if count > 0 do
      Logger.info("IncidentMemoryWorker: #{id} removed from memory (#{count} document)")
    end

    :ok
  end

  defp ingest(incident) do
    title = title(incident)
    content = content(incident)

    metadata = %{
      "kind" => "incident",
      "incident_id" => incident.id,
      "series_key" => incident.series_key,
      "rule_module" => incident.rule_module,
      "scope_key" => incident.scope_key,
      "severity_peak" => incident.severity_peak && to_string(incident.severity_peak),
      "category" => incident.category && to_string(incident.category),
      "published_at" => incident.published_at && to_string(incident.published_at),
      "recurrence_count" => incident.recurrence_count,
      "follow_ups" => incident.follow_up_numbers || []
    }

    result =
      Memory.ingest_document(title, content, source_id(incident.id),
        collection_name: @collection,
        source_type: @source_type,
        metadata: metadata
      )

    case result do
      {:ok, _} ->
        reconcile_document(incident.id, title, metadata)
        :ok

      # A pre-review import may carry a secret-looking body — don't ingest it
      # and don't retry; the write surface now rejects these too.
      {:error, :possible_secret} ->
        Logger.warning("IncidentMemoryWorker: #{incident.id} not ingested — possible secret in body")

        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The ingester's update path refreshes content/hash only — title and
  # metadata would go stale forever (recurrence_count, follow-ups). Rewrite
  # them here so the stored document always describes the current row.
  defp reconcile_document(id, title, metadata) do
    Repo.update_all(
      from(d in Document,
        join: c in assoc(d, :collection),
        where: c.name == ^@collection and d.source_id == ^source_id(id)
      ),
      set: [title: title, metadata: metadata]
    )

    :ok
  rescue
    error ->
      Logger.warning("IncidentMemoryWorker: #{id} metadata reconcile failed: #{inspect(error)}")
      :ok
  end

  # The write-up's own H1 is the best title (it carries the date and the
  # one-line description a search hit needs). Fall back to the series identity
  # for a hand-written row that ignored the template.
  defp title(%Incident{draft_markdown: markdown, rule_module: rule, scope_key: scope}) when is_binary(markdown) do
    case Regex.run(~r/^#\s+(.+)$/m, markdown) do
      [_, line] -> String.trim(line)
      _ -> fallback_title(rule, scope)
    end
  end

  defp title(%Incident{rule_module: rule, scope_key: scope}), do: fallback_title(rule, scope)

  defp fallback_title(rule, scope) do
    [rule, scope]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "Incident"
      parts -> Enum.join(parts, " on ")
    end
  end

  defp content(%Incident{draft_markdown: markdown}) when is_binary(markdown) and markdown != "", do: markdown

  defp content(%Incident{} = incident) do
    "Incident #{incident.id} (#{incident.rule_module || "unknown rule"})"
  end
end

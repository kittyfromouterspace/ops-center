defmodule OpsCenter.Agent.Memory.DocAllowlist do
  @moduledoc """
  Single source of truth for which repo paths are ingestible as document memory.

  Used at **compile time** (to bake the seed corpus into `DocumentSync`) and at
  **runtime** (to reject anything outside the allow-list before ingestion). Keep
  the rules here only — the previous duplication between the compile-time filter
  and the runtime guard was a drift hazard.
  """

  @markdown ".md"

  @doc """
  Repo-relative glob patterns for `Path.wildcard` at compile time. Broader than
  `allowed?/1` on purpose — `allowed?/1` is the precise filter applied after.
  """
  def patterns do
    [
      "CLAUDE.md",
      "docs/*.md",
      "docs/operational-knowledge/*.md",
      "docs/playbook/*.md",
      "infrastructure/runbooks/*.md",
      # Incident write-ups are DB incident reviews in v1 (docs/incidents/
      # file tier pruned from the publishing tree, B-4729).
      # Backlog *ticket* files are not compile-baked — they ingest live from
      # the DB via BacklogMemoryWorker (B-294), and the markdown ticket tier
      # itself was deleted in B-4728. The project *decision* docs below stay
      # (they become Planning.Document in B-295); they live at docs/projects/
      # since B-4728 (previously docs/backlog/{history/,}projects/).
      "docs/projects/**/*.md"
    ]
  end

  @doc "True when a repo-relative path may be ingested as a document memory."
  def allowed?(path) when is_binary(path) do
    md? = String.ends_with?(path, @markdown)

    cond do
      path == "CLAUDE.md" ->
        true

      under?(path, "docs/operational-knowledge/") ->
        md?

      under?(path, "docs/playbook/") ->
        md?

      under?(path, "infrastructure/runbooks/") ->
        md?

      # Incident files are not shipped/baked (patterns above), but the
      # runtime guard still accepts them when an installation keeps its
      # own docs/incidents/ locally (LearningLoop.sync_incidents reuses
      # allowed?/1 as its traversal fence).
      under?(path, "docs/incidents/") ->
        md?

      under?(path, "docs/projects/") ->
        md?

      # Backlog ticket files were deleted with the markdown tier (B-4728) —
      # tickets ingest live from the DB (B-294), never from files.

      # Top-level design docs (architecture, infrastructure, network-*, manifest…).
      Path.dirname(path) == "docs" ->
        md?

      true ->
        false
    end
  end

  @doc "Category label for a path (drives memory metadata + UI grouping)."
  def category("CLAUDE.md"), do: "project-guide"
  def category("docs/manifest.md"), do: "manifest"
  def category("docs/operational-knowledge/" <> _rest), do: "operational-knowledge"
  def category("docs/playbook/" <> _rest), do: "playbook"
  def category("infrastructure/runbooks/" <> _rest), do: "runbook"
  def category("docs/incidents/" <> _rest), do: "incident"
  def category("docs/projects/" <> _rest), do: "decision"
  def category("docs/" <> _rest), do: "design"
  def category(_path), do: "doc"

  defp under?(path, prefix), do: String.starts_with?(path, prefix)
end

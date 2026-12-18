defmodule OpsCenter.Agent.Memory.DocumentSync do
  @moduledoc """
  Syncs allow-listed operational documents (playbook / runbooks / incidents /
  decisions) from the release into the planning store.

  **B-300 (2026-06-22): files → `Planning.Document` rows, NOT files → memory.**
  Previously this compile-baked the doc corpus and ingested it *directly* into
  Recollect (`ops-center-docs`), a second memory-writing path alongside the live
  `Planning.Document` → `DocumentMemoryWorker` path (B-294/B-295). That redundant
  direct path is retired: `ingest/2` now upserts a `Planning.Document` row, and
  the row's `EnqueueDocMemorySync` after-action drives the single memory path. The
  compile-baked file CONTENT (`@compiled_sources`) stays — it's how the release
  carries the docs (no repo files on disk in prod) — but it now feeds rows, so the
  DB mirrors the git files and `/documents` (B-301) shows the current corpus.
  Skip-unchanged (compare to the existing row body) avoids churning the memory
  worker on every tick. Redaction still runs before the upsert.
  """

  alias OpsCenter.Agent.Memory.DocAllowlist
  alias OpsCenter.Planning.Document

  require Logger

  @repo_root File.cwd!()

  @private_key_pattern ~r/-----BEGIN [A-Z ]*PRIVATE KEY-----/
  @token_assignment_patterns [
    ~r/\b((?:api|access|secret|private|bearer|refresh)[_-]?token\s*[:=]\s*)[^\s"'`]+/i,
    ~r/\b((?:api|secret|private)[_-]?key\s*[:=]\s*)[^\s"'`]+/i,
    ~r/\b(password\s*[:=]\s*)[^\s"'`]+/i
  ]

  @compiled_source_paths DocAllowlist.patterns()
                         |> Enum.flat_map(fn pattern ->
                           Path.wildcard(Path.join(@repo_root, pattern))
                         end)
                         |> Enum.map(&Path.relative_to(&1, @repo_root))
                         |> Enum.filter(&DocAllowlist.allowed?/1)
                         |> Enum.uniq()
                         |> Enum.sort()

  for path <- @compiled_source_paths do
    @external_resource Path.join(@repo_root, path)
  end

  @compiled_sources Map.new(@compiled_source_paths, fn path ->
                      {path, File.read!(Path.join(@repo_root, path))}
                    end)

  defmodule Summary do
    @moduledoc false
    defstruct scanned: 0,
              ingested: 0,
              unchanged: 0,
              processed: 0,
              skipped: 0,
              failed: 0,
              failures: []
  end

  @doc "Return the repo-relative markdown files configured for document memory."
  def configured_sources do
    @compiled_sources
    |> Map.keys()
    |> Enum.sort()
  end

  @doc "Sync every configured document source."
  def sync_all(opts \\ []) do
    sync_paths(configured_sources(), opts)
  end

  @doc "Sync explicit repo-relative paths, rejecting anything outside the allow-list."
  def sync_paths(paths, opts \\ []) when is_list(paths) do
    process? = Keyword.get(opts, :process?, true)

    summary =
      Enum.reduce(paths, %Summary{}, fn path, summary ->
        sync_one(path, process?, summary)
      end)

    Logger.info(
      "DocumentSync: scanned=#{summary.scanned} ingested=#{summary.ingested} unchanged=#{summary.unchanged} " <>
        "processed=#{summary.processed} skipped=#{summary.skipped} failed=#{summary.failed}"
    )

    summary
  end

  def source_id(path), do: "repo-path:#{path}"

  def allowed_path?(path) when is_binary(path) do
    path
    |> normalize_relative_path()
    |> DocAllowlist.allowed?()
  end

  defp sync_one(path, process?, summary) do
    path = normalize_relative_path(path)

    if allowed_path?(path) do
      summary = %{summary | scanned: summary.scanned + 1}

      case read_and_redact(path) do
        {:ok, content} ->
          ingest(path, content, process?, summary)

        {:skip, reason} ->
          Logger.warning("DocumentSync: skipping #{path}: #{inspect(reason)}")
          %{summary | skipped: summary.skipped + 1}

        {:error, reason} ->
          Logger.warning("DocumentSync: failed reading #{path}: #{inspect(reason)}")
          record_failure(summary, path, reason)
      end
    else
      Logger.warning("DocumentSync: rejecting non-allowlisted path #{path}")
      %{summary | skipped: summary.skipped + 1}
    end
  end

  # B-300: upsert a Planning.Document row (which fires EnqueueDocMemorySync →
  # DocumentMemoryWorker → Recollect, the single memory path) instead of writing
  # memory directly. `process?` is now irrelevant (memory ingest is async via the
  # worker); kept in the signature for the caller's sake.
  defp ingest(path, content, _process?, summary) do
    if unchanged?(current_body(path), content) do
      %{summary | unchanged: summary.unchanged + 1}
    else
      params = %{
        category: DocAllowlist.category(path),
        title: title_for(path),
        body: content,
        repo: "ops_center"
      }

      case Document.upsert(path, params, authorize?: false) do
        {:ok, _doc} ->
          %{summary | ingested: summary.ingested + 1}

        {:error, reason} ->
          Logger.warning("DocumentSync: failed upserting #{path}: #{inspect(reason)}")
          record_failure(summary, path, reason)
      end
    end
  end

  # Body currently stored for this path (nil if no row yet) — so an unchanged
  # file is skipped and doesn't re-enqueue the memory worker every tick.
  defp current_body(path) do
    case Document.by_path(path, authorize?: false) do
      {:ok, %{body: body}} -> body
      _ -> nil
    end
  end

  # Trailing-whitespace-tolerant: the Document resource strips the trailing
  # newline on store, so an exact compare would never match a file that ends in
  # one. Only trailing whitespace is normalized — any real content change still
  # counts as changed.
  defp unchanged?(nil, _content), do: false

  defp unchanged?(stored, content), do: String.trim_trailing(stored) == String.trim_trailing(content)

  defp read_and_redact(path) do
    with {:ok, content} <- read_source(path) do
      redact(content)
    end
  end

  defp read_source(path) do
    case Map.fetch(@compiled_sources, path) do
      {:ok, content} -> {:ok, content}
      :error -> File.read(Path.join(@repo_root, path))
    end
  end

  defp redact(content) do
    if Regex.match?(@private_key_pattern, content) do
      {:skip, :private_key}
    else
      redacted =
        Enum.reduce(@token_assignment_patterns, content, fn pattern, acc ->
          Regex.replace(pattern, acc, "\\1[REDACTED]")
        end)

      {:ok, redacted}
    end
  end

  defp title_for(path) do
    path
    |> Path.basename(".md")
    |> String.replace(["-", "_"], " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp record_failure(summary, path, reason) do
    failure = %{path: path, reason: inspect(reason)}
    %{summary | failed: summary.failed + 1, failures: [failure | summary.failures]}
  end

  defp normalize_relative_path(path) do
    path
    |> Path.expand(@repo_root)
    |> Path.relative_to(@repo_root)
  end
end

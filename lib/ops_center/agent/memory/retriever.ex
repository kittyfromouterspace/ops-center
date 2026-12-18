defmodule OpsCenter.Agent.Memory.Retriever do
  @moduledoc """
  Retrieves Recollect context for agent chat and diagnosis prompts.
  """

  alias OpsCenter.Agent.Memory
  alias OpsCenter.Repo
  alias Recollect.Schema.Document
  alias Recollect.Schema.Entry

  require Logger

  @default_limit 6
  @default_min_score -1.0

  defmodule Result do
    @moduledoc false
    defstruct formatted: "", sources: []
  end

  @doc "Retrieve operational memory relevant to an agent chat query."
  def for_chat(query, live_context \\ "", opts \\ []) do
    search_query =
      """
      #{query}

      Live context:
      #{live_context}
      """

    retrieve(search_query, opts)
  end

  @doc "Retrieve operational memory relevant to a persisted log finding."
  def for_log_finding(finding, opts \\ []) do
    evidence =
      finding
      |> Map.get(:evidence, %{})
      |> Map.get("entries", [])
      |> Enum.take(5)
      |> Enum.map_join("\n", fn entry ->
        "#{entry["service"] || entry["app_name"] || "unknown"} #{entry["level"] || "?"}: #{entry["_msg"] || ""}"
      end)

    query =
      """
      Log finding diagnosis.

      Rule: #{finding.rule_name}
      Scope: #{finding.scope_key || "platform"}
      Severity: #{finding.severity}
      Message: #{finding.message}

      Evidence:
      #{evidence}
      """

    retrieve(query, opts)
  end

  @doc "Retrieve operational memory relevant to an alert-like struct."
  def for_alert(alert, opts \\ []) do
    query =
      """
      Alert diagnosis.

      Service: #{Map.get(alert, :service_name) || Map.get(alert, :scope_key) || "platform"}
      Severity: #{Map.get(alert, :severity)}
      Message: #{Map.get(alert, :message)}
      """

    retrieve(query, opts)
  end

  defp retrieve(query, opts) do
    if memory_available?() do
      limit = Keyword.get(opts, :limit, @default_limit)
      min_score = Keyword.get(opts, :min_score, @default_min_score)

      case Memory.search(query, tier: :both, limit: limit, min_score: min_score) do
        {:ok, context_pack} ->
          formatted = Memory.format_context(context_pack)

          %Result{
            formatted: format_memory_section(formatted),
            sources: source_summaries(context_pack)
          }

        {:error, reason} ->
          Logger.debug("Memory.Retriever: search failed: #{inspect(reason)}")
          %Result{}
      end
    else
      %Result{}
    end
  rescue
    error ->
      Logger.debug("Memory.Retriever: retrieval unavailable: #{Exception.message(error)}")
      %Result{}
  end

  defp memory_available? do
    case Memory.status() do
      %{migrated?: true} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp format_memory_section(""), do: ""

  defp format_memory_section(formatted) do
    """
    ## Retrieved Operational Memory

    The following is historical operational memory from Recollect. Treat it as learned context, not current state.

    #{formatted}
    """
  end

  defp source_summaries(%{} = context_pack) do
    chunk_sources = context_pack |> Map.get(:chunks, []) |> Enum.map(&chunk_source/1)
    entry_sources = context_pack |> Map.get(:entries, []) |> Enum.map(&entry_source/1)

    (chunk_sources ++ entry_sources)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(&{&1.kind, &1.source_id})
    |> Enum.take(@default_limit)
  end

  defp chunk_source(chunk) do
    document = chunk |> map_get("document_id") |> get_document()
    metadata = (document && document.metadata) || %{}

    %{
      kind: :document,
      title: document_title(document, metadata),
      source_id: (document && document.source_id) || map_get(chunk, "document_id"),
      score: map_get(chunk, "score"),
      source_link: metadata["relative_path"] || metadata["source_link"],
      entry_type: metadata["category"] || "document",
      metadata: metadata
    }
  end

  defp entry_source(entry) do
    stored_entry = entry |> map_get("id") |> get_entry()
    metadata = (stored_entry && stored_entry.metadata) || map_get(entry, "metadata") || %{}

    %{
      kind: :entry,
      title: metadata["source_link"] || metadata["relative_path"] || entry_summary(entry, stored_entry),
      source_id: (stored_entry && stored_entry.source_id) || map_get(entry, "id"),
      score: map_get(entry, "score"),
      source_link: metadata["source_link"] || metadata["relative_path"],
      entry_type: (stored_entry && stored_entry.entry_type) || map_get(entry, "entry_type") || "memory",
      metadata: metadata
    }
  end

  defp get_document(nil), do: nil

  defp get_document(id) do
    Repo.get(Document, normalize_uuid(id))
  rescue
    _ -> nil
  end

  defp get_entry(nil), do: nil

  defp get_entry(id) do
    Repo.get(Entry, normalize_uuid(id))
  rescue
    _ -> nil
  end

  defp document_title(nil, metadata), do: metadata["relative_path"] || "Document memory"
  defp document_title(%{title: title}, _metadata) when is_binary(title), do: title
  defp document_title(_document, metadata), do: metadata["relative_path"] || "Document memory"

  defp entry_summary(entry, nil), do: map_get(entry, "summary") || map_get(entry, "content") || "Operational memory"

  defp entry_summary(_entry, %{summary: summary}) when is_binary(summary), do: summary

  defp entry_summary(_entry, %{content: content}) when is_binary(content), do: String.slice(content, 0, 80)

  defp entry_summary(entry, _stored), do: map_get(entry, "summary") || "Operational memory"

  defp map_get(map, key) when is_map(map), do: map[key] || map[atom_key(key)]
  defp map_get(_map, _key), do: nil

  defp atom_key("content"), do: :content
  defp atom_key("document_id"), do: :document_id
  defp atom_key("entry_type"), do: :entry_type
  defp atom_key("id"), do: :id
  defp atom_key("metadata"), do: :metadata
  defp atom_key("score"), do: :score
  defp atom_key("summary"), do: :summary

  defp normalize_uuid(id) when is_binary(id) and byte_size(id) == 16 do
    case Ecto.UUID.load(id) do
      {:ok, uuid} -> uuid
      :error -> id
    end
  end

  defp normalize_uuid(id), do: id
end

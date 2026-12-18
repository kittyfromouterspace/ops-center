defmodule OpsCenter.Agent.Memory do
  @moduledoc """
  Narrow OpsCenter facade over Recollect.

  Agent code should call this module instead of calling Recollect directly so
  owner/scope defaults, redaction guardrails, and degraded-mode handling stay
  consistent.
  """

  import Bitwise
  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias OpsCenter.Agent.ContextBuilder
  alias OpsCenter.Agent.Memory.Credentials
  alias OpsCenter.Agent.MemoryStaging
  alias OpsCenter.Domain.Project
  alias OpsCenter.Repo
  alias Recollect.Schema.Entry
  alias Recollect.Sleep

  # Cross-team "shared" project-memory scope (B-244/B-245 project memory). Project
  # memories use `scope_id = Project.id`; team-wide lessons that should surface in
  # every project use this dedicated sentinel scope. We use an explicit sentinel
  # rather than `nil` so a single Recollect scoped search returns it — "project +
  # shared" is then two existing single-scope searches merged here, no Recollect
  # change required. Distinct from the in-cluster agent's operational scope.
  @shared_scope_id "00000000-0000-0000-0000-000000000010"
  @shared_slug "shared"

  # Operational-knowledge tier: ops_center's curated ops corpus
  # (`docs/operational-knowledge`, synced by `DocumentSync`) + the in-cluster
  # agent's operational memory all live in this scope (`ContextBuilder.agent_scope_id/0`).
  # It is a GLOBAL READ tier: every project/group search includes it, so any
  # project's agents get fleet operational knowledge (recovery recipes, deploy
  # traps) without seeing other projects' memory. Addressed with the reserved
  # slug `"ops"` for deliberate writes that everyone reads.
  @ops_slug "ops"
  @ops_scope_id ContextBuilder.agent_scope_id()

  # Mission groups (B-309): a middle scope tier between project and shared.
  # Addressed with the reserved `group:<slug>` prefix (mirrors "shared"), so a
  # group "example_app" never collides with the project "example_app". The group's
  # scope_id is DERIVED (UUIDv5 over a fixed namespace), not stored — stable and
  # collision-free on every node with zero schema (decision doc D5).
  @group_prefix "group:"
  @group_namespace "5f4d2e8a-1c3b-4a6d-9e7f-2b8c0d1a3e5f"

  @recollect_tables ~w(
    recollect_collections
    recollect_documents
    recollect_chunks
    recollect_entities
    recollect_relations
    recollect_pipeline_runs
    recollect_entries
    recollect_edges
  )

  @secret_patterns [
    ~r/-----BEGIN [A-Z ]*PRIVATE KEY-----/,
    ~r/\b(?:api|access|secret|private|bearer|refresh)[_-]?token\s*[:=](?!\s*\[REDACTED\])/i,
    ~r/\b(?:api|secret|private)[_-]?key\s*[:=](?!\s*\[REDACTED\])/i,
    ~r/\bpassword\s*[:=](?!\s*\[REDACTED\])/i
  ]

  @doc "Store a lightweight operational memory entry."
  def remember(content, opts \\ []) when is_binary(content) do
    with :ok <- reject_possible_secret(content) do
      Recollect.Knowledge.remember(content, default_opts(opts))
    end
  end

  @doc "Store a lightweight memory entry once for a deterministic source id."
  def remember_once(content, opts) when is_binary(content) and is_list(opts) do
    source_id = Keyword.get(opts, :source_id)
    opts = default_opts(opts)

    with :ok <- reject_possible_secret(content),
         false <- entry_exists?(source_id, opts) do
      Recollect.Knowledge.remember(content, opts)
    else
      true -> {:ok, :unchanged}
      error -> error
    end
  end

  @doc "Search operational memory and return a Recollect context pack."
  def search(query, opts \\ []) when is_binary(query) do
    Recollect.Search.search(query, default_opts(opts))
  end

  @doc "Format a Recollect context pack for prompt injection."
  def format_context(context_pack) when is_map(context_pack) do
    Recollect.Search.ContextFormatter.format(context_pack)
  end

  @doc """
  The reserved slug for cross-team shared project memory.

  Passing this as the project to `remember_for_project/3` writes a team-wide
  memory; every project's `search_for_project/3` surfaces it alongside its own.
  """
  def shared_slug, do: @shared_slug

  @doc """
  Store a project-scoped memory (B-245 project memory, written over MCP).

  `project_slug` is an `OpsCenter.Domain.Project` slug, or `"shared"` for a
  team-wide memory. Stamps `metadata.project` and any `:author`/`:agent` opts so
  authorship is auditable, then writes through Recollect under the project's
  scope and the shared cross-team owner so the graph stays connected.
  """
  def remember_for_project(content, project_slug, opts \\ []) when is_binary(content) do
    with {:ok, scope_id} <- resolve_scope(project_slug),
         :ok <- reject_possible_secret(content) do
      group = group_label(project_slug)

      metadata =
        opts
        |> Keyword.get(:metadata, %{})
        |> Map.put("project", project_slug)
        |> maybe_put("group", group)
        |> maybe_put("author", Keyword.get(opts, :author))
        |> maybe_put("agent", Keyword.get(opts, :agent))

      Recollect.Knowledge.remember(content,
        owner_id: ContextBuilder.agent_owner_id(),
        scope_id: scope_id,
        tags: scope_tags(project_slug, group, opts),
        metadata: metadata,
        source: Keyword.get(opts, :source, "agent"),
        source_id: Keyword.get(opts, :source_id)
      )
    end
  end

  @doc """
  Search a project's memory across its scope chain, returning a single merged
  Recollect context pack (format it with `format_context/1`):

    * a project slug → project + its group (if any) + shared
    * `"group:<slug>"` → the group + every member project + shared
    * `"shared"` → shared only

  (Three-tier scope, B-309. Results are de-duplicated with project/group results
  taking priority over shared.)
  """
  def search_for_project(query, project_slug, opts \\ []) when is_binary(query) do
    with {:ok, scopes} <- resolve_read_scopes(project_slug) do
      scopes
      |> Enum.map(fn scope -> Recollect.Search.search(query, scoped_opts(scope, opts)) end)
      |> merge_all()
    end
  end

  @doc """
  Stage a (possibly noisy) note into a project's fleet-wide staging buffer.

  Used by the bulk harvester and any "capture now, distill later" path: raw agent
  notes land in the durable `OpsCenter.Agent.MemoryStaging` table (shared across
  the cluster, survives restarts), then `sleep_project/2` distills them into
  permanent memory. Secret-bearing content is rejected here so it never lands.
  `:importance` (0.0–1.0) feeds the heuristic distiller fallback.
  """
  def stage_for_project(content, project_slug, opts \\ []) when is_binary(content) do
    with {:ok, _scope_id} <- resolve_scope(project_slug),
         :ok <- reject_possible_secret(content) do
      MemoryStaging.create(
        %{
          project_slug: project_slug,
          content: content,
          importance: Keyword.get(opts, :importance, 0.0),
          agent: opts[:agent],
          author: opts[:author],
          tags: opts[:tags] || [],
          metadata: opts |> Keyword.get(:metadata, %{}) |> stringify_keys()
        },
        authorize?: false
      )
    end
  end

  @doc """
  The "sleep" phase for a project: distill its staged notes into permanent,
  project-scoped memory, then delete the staged rows.

  Distillation uses `Recollect.Sleep` (LLM distiller when credentials are
  configured, else an importance + overlap heuristic), but each survivor is
  persisted through `remember_for_project/3` so the secret guard, scope, owner,
  embeddings, and authorship stamping all stay consistent with direct writes.

  Returns `{:ok, %{candidates, distilled, promoted, flushed}}`.
  """
  def sleep_project(project_slug, opts \\ []) do
    with {:ok, _scope_id} <- resolve_scope(project_slug),
         {:ok, staged} <- MemoryStaging.for_project(project_slug, authorize?: false) do
      candidates = Enum.map(staged, &staging_to_candidate/1)
      items = Sleep.distill(candidates, distill_opts(opts))

      promoted =
        Enum.count(items, fn item ->
          case remember_for_project(item.content, project_slug,
                 tags: item[:tags] || [],
                 author: opts[:author],
                 agent: opts[:agent],
                 metadata: Map.put(item[:metadata] || %{}, "origin", "sleep")
               ) do
            {:ok, _} -> true
            _ -> false
          end
        end)

      flushed = Enum.count(staged, fn row -> match?(:ok, Ash.destroy(row, authorize?: false)) end)

      {:ok,
       %{
         candidates: length(staged),
         distilled: length(items),
         promoted: promoted,
         flushed: flushed
       }}
    end
  end

  @doc "Distinct project slugs that currently have staged notes awaiting a sleep."
  def pending_staging_projects do
    case MemoryStaging.list(authorize?: false) do
      {:ok, rows} -> rows |> Enum.map(& &1.project_slug) |> Enum.uniq()
      _ -> []
    end
  end

  defp staging_to_candidate(row) do
    %{content: row.content, importance: row.importance || 0.0, metadata: row.metadata || %{}}
  end

  defp distill_opts(opts) do
    Keyword.take(opts, [:use_llm, :importance_threshold, :merge_threshold, :distiller])
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  @doc """
  Resolve a slug to the SINGLE Recollect scope id to **write** to: `"shared"` →
  the shared scope, `"ops"` → the operational-knowledge scope, `"group:<slug>"` →
  the derived group scope, any other slug → that project (must exist). A write
  always targets exactly one scope — it is never fanned out to members (use
  `resolve_read_scopes/1` for read expansion).
  """
  def resolve_scope(@shared_slug), do: {:ok, @shared_scope_id}

  def resolve_scope(@ops_slug), do: {:ok, @ops_scope_id}

  def resolve_scope(@group_prefix <> slug) when slug != "", do: {:ok, group_scope_id(slug)}

  def resolve_scope(slug) when is_binary(slug) do
    case Project.by_slug(slug, authorize?: false) do
      {:ok, %{id: id}} -> {:ok, id}
      _ -> {:error, :unknown_project}
    end
  end

  @doc """
  Resolve a slug to the ORDERED list of scope ids to **read**. Project/group
  results take priority over the two global tiers (operational knowledge +
  shared) in the merge:

    * `"shared"` → `[shared]`; `"ops"` → `[ops-knowledge]` (target a single tier)
    * `"group:<slug>"` → `[group, member projects…, ops-knowledge, shared]`
    * project slug → `[project, group?, ops-knowledge, shared]`

  Every project/group read includes the **operational-knowledge** tier (so each
  project's agents get ops_center's fleet knowledge) and **shared** — but never
  another project's scope. That is the logical boundary.
  """
  def resolve_read_scopes(@shared_slug), do: {:ok, [@shared_scope_id]}

  def resolve_read_scopes(@ops_slug), do: {:ok, [@ops_scope_id]}

  def resolve_read_scopes(@group_prefix <> slug) when slug != "" do
    members = member_project_scope_ids(slug)
    {:ok, Enum.uniq([group_scope_id(slug)] ++ members ++ global_tiers())}
  end

  def resolve_read_scopes(slug) when is_binary(slug) do
    case Project.by_slug(slug, authorize?: false) do
      {:ok, project} ->
        group = if project.mission_group, do: [group_scope_id(project.mission_group)], else: []
        {:ok, Enum.uniq([project.id] ++ group ++ global_tiers())}

      _ ->
        {:error, :unknown_project}
    end
  end

  # The two globally-included read tiers, lowest priority (after project/group).
  defp global_tiers, do: [@ops_scope_id, @shared_scope_id]

  # The group a write/stamp belongs to: the group slug for a `group:` address,
  # the project's mission_group for a project slug, nil for shared/ops/unknown.
  defp group_label(@shared_slug), do: nil
  defp group_label(@ops_slug), do: nil
  defp group_label(@group_prefix <> slug), do: slug

  defp group_label(slug) do
    case Project.by_slug(slug, authorize?: false) do
      {:ok, %{mission_group: group}} -> group
      _ -> nil
    end
  end

  defp member_project_scope_ids(group_slug) do
    Repo.all(from(p in Project, where: p.mission_group == ^group_slug, select: p.id))
  rescue
    _ -> []
  end

  # Deterministic UUIDv5 group scope id — same slug → same id on every node, no
  # storage. (Elixir has no stdlib UUIDv5; this is the namespace+SHA-1 variant.)
  defp group_scope_id(slug), do: uuid5(@group_namespace, slug)

  defp uuid5(namespace, name) do
    ns = namespace |> String.replace("-", "") |> Base.decode16!(case: :mixed)

    <<u0, u1, u2, u3, u4, u5, u6, u7, u8, u9, u10, u11, u12, u13, u14, u15, _rest::binary>> =
      :crypto.hash(:sha, ns <> name)

    u6 = (u6 &&& 0x0F) ||| 0x50
    u8 = (u8 &&& 0x3F) ||| 0x80

    <<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>> =
      <<u0, u1, u2, u3, u4, u5, u6, u7, u8, u9, u10, u11, u12, u13, u14, u15>>

    Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))
  end

  defp scoped_opts(scope_id, opts) do
    Keyword.merge(
      [owner_id: ContextBuilder.agent_owner_id(), scope_id: scope_id],
      Keyword.take(opts, [:limit, :tier, :hops, :min_score])
    )
  end

  defp scope_tags(project_slug, group, opts) do
    base = opts |> Keyword.get(:tags, []) |> List.wrap()

    scope =
      case project_slug do
        @group_prefix <> slug -> ["group:#{slug}"]
        @shared_slug -> ["project:shared"]
        @ops_slug -> ["ops"]
        slug -> ["project:#{slug}"] ++ if(group, do: ["group:#{group}"], else: [])
      end

    Enum.uniq(base ++ scope)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Fold N scope packs into one, project/group priority (dedup keeps first seen).
  defp merge_all([pack]), do: pack

  defp merge_all([first | rest]), do: Enum.reduce(rest, first, fn pack, acc -> merge_packs(acc, pack) end)

  defp merge_packs({:ok, a}, {:ok, b}) do
    {:ok,
     %{
       chunks: dedup_by_id(a.chunks ++ b.chunks),
       entries: dedup_by_id(a.entries ++ b.entries),
       related_entries: dedup_by_id(a.related_entries ++ b.related_entries),
       entities: dedup_by_id(a.entities ++ b.entities),
       relations: dedup_by_id(a.relations ++ b.relations),
       query: a.query
     }}
  end

  defp merge_packs({:ok, _} = ok, _error), do: ok
  defp merge_packs(_error, {:ok, _} = ok), do: ok
  defp merge_packs(error, _), do: error

  defp dedup_by_id(items) do
    Enum.uniq_by(items, fn item -> Map.get(item, "id") || Map.get(item, :id) || item end)
  end

  @doc "Ingest a document into the Recollect full pipeline."
  def ingest_document(title, content, source_id, opts \\ []) when is_binary(title) and is_binary(content) do
    with :ok <- reject_possible_secret(content) do
      Recollect.Pipeline.Ingester.ingest(title, content,
        owner_id: owner_id(opts),
        scope_id: scope_id(opts),
        collection_name: Keyword.get(opts, :collection_name, "ops-center"),
        source_type: Keyword.get(opts, :source_type, "manual"),
        source_id: source_id,
        metadata: Keyword.get(opts, :metadata, %{})
      )
    end
  end

  @doc "Run Recollect's document processing pipeline."
  def process_document(document, opts \\ []) do
    with :ok <- document |> document_content() |> reject_possible_secret() do
      Recollect.Pipeline.process(document, opts)
    end
  end

  @doc "Secret-free operational status for UI surfaces."
  def status do
    credential_status = Credentials.status()
    table_status = table_status()

    %{
      configured?: credential_status.configured?,
      provider: credential_status.provider,
      model: credential_status.model,
      migrated?: table_status.migrated?,
      entry_count: table_status.entry_count,
      document_count: table_status.document_count,
      last_sync_at: table_status.last_sync_at
    }
  end

  defp default_opts(opts) do
    opts
    |> Keyword.put_new(:owner_id, ContextBuilder.agent_owner_id())
    |> Keyword.put_new(:scope_id, ContextBuilder.agent_scope_id())
  end

  defp owner_id(opts), do: Keyword.get(opts, :owner_id, ContextBuilder.agent_owner_id())
  defp scope_id(opts), do: Keyword.get(opts, :scope_id, ContextBuilder.agent_scope_id())

  defp entry_exists?(nil, _opts), do: false

  defp entry_exists?(source_id, opts) do
    owner_id = Keyword.fetch!(opts, :owner_id)
    scope_id = Keyword.get(opts, :scope_id)

    query =
      from(e in Entry,
        where: e.source_id == ^source_id and e.owner_id == ^owner_id and e.scope_id == ^scope_id,
        limit: 1
      )

    Repo.exists?(query)
  end

  @doc """
  True when `content` looks like it contains a secret (private key, api/secret
  token, or password assignment). Shared guard so write surfaces beyond the
  agent — e.g. the planning store (B-291) — reject secret-bearing input with the
  same patterns instead of duplicating them.
  """
  def possible_secret?(nil), do: false

  def possible_secret?(content) when is_binary(content) do
    Enum.any?(@secret_patterns, &Regex.match?(&1, content))
  end

  defp reject_possible_secret(nil), do: :ok

  defp reject_possible_secret(content) when is_binary(content) do
    if possible_secret?(content) do
      {:error, :possible_secret}
    else
      :ok
    end
  end

  defp document_content(%{content: content}) when is_binary(content), do: content
  defp document_content(_document), do: nil

  defp table_status do
    if recollect_tables_exist?() do
      loaded_table_status()
    else
      %{migrated?: false, entry_count: nil, document_count: nil, last_sync_at: nil}
    end
  end

  defp recollect_tables_exist? do
    cache_key = {__MODULE__, :recollect_tables_exist?}

    if :persistent_term.get(cache_key, nil) do
      true
    else
      result = query_recollect_tables_exist?()
      if result, do: :persistent_term.put(cache_key, true)
      result
    end
  rescue
    _ -> false
  end

  defp query_recollect_tables_exist? do
    projections =
      @recollect_tables
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {_table, index} -> "to_regclass($#{index}) IS NOT NULL" end)

    case SQL.query(Repo, "SELECT #{projections}", @recollect_tables) do
      {:ok, %{rows: [row]}} -> Enum.all?(row)
      _ -> false
    end
  end

  defp loaded_table_status do
    sql = """
    SELECT
      (SELECT count(*) FROM recollect_entries) AS entry_count,
      (SELECT count(*) FROM recollect_documents) AS document_count,
      (
        SELECT max(timestamp)
        FROM (
          SELECT max(updated_at) AS timestamp FROM recollect_entries
          UNION ALL
          SELECT max(updated_at) AS timestamp FROM recollect_documents
        ) sync_times
      ) AS last_sync_at
    """

    case SQL.query(Repo, sql, []) do
      {:ok, %{rows: [[entry_count, document_count, last_sync_at]]}} ->
        %{
          migrated?: true,
          entry_count: entry_count,
          document_count: document_count,
          last_sync_at: normalize_timestamp(last_sync_at)
        }

      _ ->
        %{migrated?: true, entry_count: nil, document_count: nil, last_sync_at: nil}
    end
  rescue
    _ -> %{migrated?: true, entry_count: nil, document_count: nil, last_sync_at: nil}
  end

  defp normalize_timestamp(%DateTime{} = timestamp), do: timestamp

  defp normalize_timestamp(%NaiveDateTime{} = timestamp), do: DateTime.from_naive!(timestamp, "Etc/UTC")

  defp normalize_timestamp(_timestamp), do: nil
end

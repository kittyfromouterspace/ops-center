defmodule OpsCenter.Agent.MemoryEntry do
  @moduledoc """
  MCP-facing surface for per-project, cross-team agent memory (B-244/B-245).

  Memory lives in Recollect, not in a table, so this resource has no data layer —
  it exists only to expose two generic actions as MCP tools (`search_memory`,
  `remember_memory`) via the `AshAi` `tool` macro in `OpsCenter.Domain`. Both
  delegate to `OpsCenter.Agent.Memory`, which owns scope resolution, the
  "project + shared" merge, and secret redaction.

  Auth (B-4846): `OpsCenter.Access.memory_read?/2` / `memory_write?/2` — a
  project's memory is reachable by its members and fleet operators; `ops` /
  `shared` are readable by every key, `group:*` only by fleet operators; the
  pools are written only by admins and `agent_principal` keys.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Agent.Memory

  actions do
    action :search, :string do
      description "Search a project's memory plus the shared cross-team pool. Returns a formatted context pack."

      argument :project, :string do
        allow_nil? false

        description ~s{Project slug (e.g. "ops_center"), "group:<slug>" for a product family, "ops" for ops_center operational knowledge, or "shared" for the cross-team pool.}
      end

      argument :query, :string do
        allow_nil? false
        description "Free-text query to retrieve relevant memories for."
      end

      argument :limit, :integer do
        allow_nil? true
        description "Maximum number of memories to retrieve (default: Recollect's default)."
      end

      run fn input, _context ->
        project = input.arguments.project
        query = input.arguments.query
        opts = if input.arguments[:limit], do: [limit: input.arguments.limit], else: []

        try do
          case Memory.search_for_project(query, project, opts) do
            {:ok, pack} ->
              # Scrub invalid UTF-8 before returning. AshAi JSON-encodes the
              # result AFTER this run returns, so a stray byte in stored memory
              # content (e.g. 0x99 / a Windows-1252 "™" from an imported doc)
              # raises Jason.EncodeError there — OUTSIDE this rescue — and surfaces
              # to the MCP client as an opaque "unexpected error occurred" (B-321),
              # breaking search_memory for every query that retrieves that chunk.
              # String.replace_invalid/1 swaps bad bytes for U+FFFD so the context
              # pack always encodes.
              {:ok, String.replace_invalid(Memory.format_context(pack))}

            {:error, :unknown_project} ->
              {:error, tool_error("unknown project: #{project}")}

            {:error, :no_embedding_provider} ->
              {:error, tool_error(embeddings_unconfigured_msg())}

            {:error, reason} ->
              {:error, tool_error("memory search failed: #{inspect(reason)}")}
          end
        rescue
          # Never surface a raw "unexpected error occurred" to MCP clients — make the
          # crash legible, including where it came from (our only window into
          # prod-only failures, since app logs aren't reachable from a client).
          exception ->
            {:error, tool_error("memory search crashed: #{Exception.message(exception)} @ #{crash_site(__STACKTRACE__)}")}
        end
      end
    end

    action :remember, :map do
      description "Store a durable memory for a project (or the shared cross-team pool)."

      argument :project, :string do
        allow_nil? false

        description ~s{Project slug (e.g. "ops_center"), "group:<slug>" for a family-wide memory, "ops" for an ops_center operational lesson, or "shared" for a team-wide memory.}
      end

      argument :content, :string do
        allow_nil? false

        description "The memory to store. One durable fact/lesson. Secret-bearing content is rejected."
      end

      argument :tags, {:array, :string} do
        allow_nil? true
        description "Optional tags to attach for later filtering."
      end

      argument :agent, :string do
        allow_nil? true

        description "Optional name of the coding agent writing this (e.g. claude_code, codex, opencode)."
      end

      run fn input, context ->
        args = input.arguments
        author = context.actor && to_string(context.actor.email)

        opts = [
          author: author,
          agent: args[:agent],
          tags: args[:tags] || [],
          source: "agent"
        ]

        case Memory.remember_for_project(args.content, args.project, opts) do
          {:ok, :unchanged} ->
            {:ok, %{"status" => "unchanged", "project" => args.project}}

          {:ok, %{id: id}} ->
            {:ok, %{"status" => "stored", "id" => id, "project" => args.project}}

          {:error, :unknown_project} ->
            {:error, tool_error("unknown project: #{args.project}")}

          {:error, :possible_secret} ->
            {:error, tool_error("rejected: content looks like it contains a secret")}

          {:error, reason} ->
            {:error, tool_error("memory write failed: #{inspect(reason)}")}
        end
      end
    end

    action :stage, :map do
      description """
      Stage a raw (possibly noisy) note for a project into the fleet-wide buffer.
      The scheduled sleep distills staged notes into permanent memory. This is the
      bulk-import path for remote clients (e.g. the recollect harvest MCP sink);
      prefer `remember` for a single deliberate memory.
      """

      argument :project, :string do
        allow_nil? false
        description ~s{Project slug (e.g. "app_a"), "group:<slug>", "ops", or "shared".}
      end

      argument :content, :string do
        allow_nil? false
        description "The raw note to stage. Secret-bearing content is rejected."
      end

      argument :importance, :float do
        allow_nil? true
        description "Optional 0.0–1.0 signal estimate; feeds the heuristic distiller fallback."
      end

      argument :tags, {:array, :string}, allow_nil?: true
      argument :agent, :string, allow_nil?: true

      argument :node_id, :string do
        allow_nil? true
        description "Optional originating machine identity (user@host) for audit."
      end

      run fn input, context ->
        args = input.arguments
        author = context.actor && to_string(context.actor.email)
        metadata = if args[:node_id], do: %{"node_id" => args.node_id}, else: %{}

        opts = [
          author: author,
          agent: args[:agent],
          tags: args[:tags] || [],
          importance: args[:importance] || 0.0,
          metadata: metadata
        ]

        case Memory.stage_for_project(args.content, args.project, opts) do
          {:ok, _} ->
            {:ok, %{"status" => "staged", "project" => args.project}}

          {:error, :unknown_project} ->
            {:error, tool_error("unknown project: #{args.project}")}

          {:error, :possible_secret} ->
            {:error, tool_error("rejected: content looks like it contains a secret")}

          {:error, reason} ->
            {:error, tool_error("memory stage failed: #{inspect(reason)}")}
        end
      end
    end
  end

  # Wrap a message as an InvalidArgument so AshAi renders it for MCP clients
  # (a plain-string error becomes an opaque "unexpected error occurred").
  defp tool_error(message) do
    Ash.Error.Action.InvalidArgument.exception(field: :input, message: message)
  end

  # Top stack frames of a crash, compact, for legible MCP error messages.
  defp crash_site(stacktrace) do
    stacktrace
    |> Enum.take(4)
    |> Enum.map_join(" <- ", fn {mod, fun, arity, info} ->
      arity = if is_list(arity), do: length(arity), else: arity
      loc = if info[:file], do: " (#{info[:file]}:#{info[:line]})", else: ""
      "#{inspect(mod)}.#{fun}/#{arity}#{loc}"
    end)
  end

  defp embeddings_unconfigured_msg do
    "memory search is unavailable: embeddings are not configured on this OpsCenter " <>
      "(set the llm/embedding_api_key secret). Writes still work; retrieval needs embeddings."
  end

  policies do
    # B-4846: a project's memory is its members' (or a fleet operator's); the
    # cross-project pools are read by all but written only by admins and
    # agent principals. See OpsCenter.Access.
    policy always() do
      access_type :strict
      authorize_if OpsCenter.Access.Checks.MemoryAccess
    end
  end
end

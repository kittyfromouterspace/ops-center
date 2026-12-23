defmodule OpsCenter.Domain.McpToolCall do
  @moduledoc """
  Append-only record of every MCP tool call (B-800).

  ## Why

  Before this, tool calls were completely unrecorded. `ash_ai` emits no
  telemetry from its MCP server or tool execution (verified against 0.7.2 —
  zero `:telemetry` calls in either), and JSON-RPC returns errors inside an
  **HTTP 200**, so the request log could not even distinguish a working call
  from a rejected one. A key calling a tool wrong fifty times looked identical
  to one that never called it.

  That made "how do agents actually use our tools?" unanswerable, and every
  ergonomics judgement anecdote. The whole `mcp-tool-ergonomics` family was
  scoped from one engineer's observations in one session precisely because
  there was no data to scope it from.

  ## What is recorded, and what deliberately is not

  Tool name, actor, outcome, error class, duration, response size, and the
  **argument KEYS** — not their values. Arguments carry secrets
  (`set_secret`), operator SQL (`run_project_query`) and ticket prose; the
  shape of a call answers the ergonomics questions ("which required argument do
  callers keep omitting?") without turning an audit table into a second copy of
  the things we encrypt.

  `result_bytes` is the metric B-801 needs: payload size is the thing being
  fixed there, and a before/after on real traffic is the only honest way to
  show it moved.

  ## Best-effort

  A recording failure must never fail a tool call — the same rule
  `OpsCenter.Domain.QueryAudit` follows. The plug logs and moves on.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @outcomes [:ok, :error]

  # Coarse buckets, derived from the error text because that is all JSON-RPC
  # gives back. The point is to spot a PATTERN — "callers keep getting
  # invalid_argument on this tool" — not to reconstruct the exact error.
  @error_classes [:forbidden, :not_found, :invalid_argument, :unknown]

  @doc "Recordable outcomes."
  def outcomes, do: @outcomes

  @doc "Coarse error buckets."
  def error_classes, do: @error_classes

  postgres do
    table "mcp_tool_calls"
    repo OpsCenter.Repo

    custom_indexes do
      # The two queries this table exists to answer: "how is this tool doing
      # lately" and "what happened in the last N hours".
      index [:tool_name, :called_at]
      index [:called_at]
    end
  end

  code_interface do
    define :record, args: [:tool_name]
    define :recent
    define :usage
  end

  actions do
    defaults [:read]

    create :record do
      primary? true

      accept [
        :tool_name,
        :actor_id,
        :actor_email,
        :outcome,
        :error_class,
        :error_message,
        :duration_ms,
        :result_bytes,
        :argument_keys,
        :called_at
      ]
    end

    read :recent do
      argument :tool_name, :string, allow_nil?: true
      argument :outcome, :atom, allow_nil?: true, constraints: [one_of: @outcomes]

      filter expr(
               (is_nil(^arg(:tool_name)) or tool_name == ^arg(:tool_name)) and
                 (is_nil(^arg(:outcome)) or outcome == ^arg(:outcome))
             )

      prepare build(sort: [called_at: :desc], limit: 100)
    end

    # The aggregate view — the actual point of the table. A per-call listing
    # answers nothing on its own; "which tools error, which are never called,
    # which return the most bytes" is the question.
    action :usage, {:array, :map} do
      description """
      Per-tool MCP usage over a window (default 7 days): calls, errors, error
      classes, median and max response bytes, and when it was last called.
      Tools that were never called in the window do not appear — that absence
      is itself a finding.
      """

      argument :since_days, :integer do
        allow_nil? true
        constraints min: 1, max: 365
        description "How many days back to aggregate (default 7)."
      end

      run fn input, _context ->
        {:ok, usage_rows(input.arguments[:since_days] || 7)}
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    # Read mirrors the other operational-observability resources: any
    # authenticated key may look. There is nothing sensitive here by
    # construction — that is why argument VALUES are not stored.
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
      authorize_if actor_attribute_equals(:platform_role, :mission_user)
    end

    policy action(:usage) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:platform_role, :user)
      authorize_if actor_attribute_equals(:platform_role, :mission_user)
    end

    # Written only by the recording plug, which runs with no actor on the auth
    # path — same shape as BacklogActivity's create policy.
    policy action_type(:create) do
      authorize_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :tool_name, :string do
      allow_nil? false
      public? true
    end

    attribute :actor_id, :uuid do
      public? true
    end

    attribute :actor_email, :string do
      public? true
    end

    attribute :outcome, :atom do
      constraints one_of: @outcomes
      allow_nil? false
      public? true
    end

    attribute :error_class, :atom do
      constraints one_of: @error_classes
      public? true
    end

    # The error TEXT is kept (truncated) because "invalid_argument" alone does
    # not tell you which argument. It is server-generated, never caller input.
    attribute :error_message, :string do
      public? true
    end

    attribute :duration_ms, :integer do
      public? true
    end

    attribute :result_bytes, :integer do
      public? true
    end

    # SHAPE, not values. See the moduledoc.
    attribute :argument_keys, {:array, :string} do
      default []
      public? true
    end

    attribute :called_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      public? true
    end

    create_timestamp :inserted_at, public?: true
  end

  # --- usage aggregation -----------------------------------------------------

  defp usage_rows(since_days) do
    """
    SELECT tool_name,
           count(*),
           count(*) FILTER (WHERE outcome = 'error'),
           coalesce(array_agg(DISTINCT error_class::text) FILTER (WHERE error_class IS NOT NULL), '{}'),
           percentile_disc(0.5) WITHIN GROUP (ORDER BY result_bytes),
           max(result_bytes),
           percentile_disc(0.5) WITHIN GROUP (ORDER BY duration_ms),
           max(called_at)
    FROM mcp_tool_calls
    WHERE called_at > (now() AT TIME ZONE 'utc') - make_interval(days => $1)
    GROUP BY tool_name
    ORDER BY count(*) DESC
    """
    # B-5196: a report over days of calls; the read replica when it runs.
    |> OpsCenter.ReadRepo.query!([since_days])
    |> Map.get(:rows)
    |> Enum.map(fn [tool, calls, errors, classes, p50_bytes, max_bytes, p50_ms, last] ->
      %{
        "tool" => tool,
        "calls" => calls,
        "errors" => errors,
        "error_classes" => classes,
        "median_result_bytes" => p50_bytes,
        "max_result_bytes" => max_bytes,
        "median_duration_ms" => p50_ms,
        # Raw SQL over a `timestamp without time zone` column hands back a
        # NaiveDateTime, not a DateTime.
        "last_called_at" => last && NaiveDateTime.to_iso8601(last)
      }
    end)
  end
end

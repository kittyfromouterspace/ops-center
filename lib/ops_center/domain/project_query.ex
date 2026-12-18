defmodule OpsCenter.Domain.ProjectQuery do
  @moduledoc """
  MCP surface for the read-only project-DB query capability (B-528, epic B-525).

  A data-layer-less Ash resource (the `FleetStatus` pattern) exposing a single
  generic action, `run_project_query`, wired as the MCP tool of the same name.
  It performs an **early-rejection** SQL guard and delegates execution to
  `OpsCenter.Infrastructure.ProjectQuery`, which is where the real read-only
  enforcement lives (the `<slug>_ro` role + read-only transaction).

  The SQL guard here is NOT the security boundary — see `docs/project-db-query.md`
  §1. It rejects obvious non-reads and multi-statement input for a clean error,
  and wraps the query in a bounded subquery so the database (not the app) caps the
  row count. Anything that slips past it (e.g. a writable CTE) is still rejected by
  the role's read-only transaction.

  Access (B-531): a caller with a `User.db_query_group` tag is confined to that
  mission group (overriding admin — a example_app-tagged key can't reach Local
  Foundation and vice-versa); an untagged caller uses the default rule (admin ⇒ any
  enabled project, else member of the queried project). Enforced by
  `OpsCenter.Domain.ProjectQuery.Checks.DbQueryAccess` against the `project`
  argument. The tag confines only this tool, not any other access.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Domain.QueryAudit
  alias OpsCenter.Infrastructure.ProjectQuery, as: Broker

  require Logger

  @default_limit 100
  @max_limit 1_000
  @sql_audit_max 2_000

  actions do
    action :run_project_query, :map do
      description """
      Run a READ-ONLY SQL query against a project's database, addressed by slug. \
      Only projects an operator has enabled (Project.agent_query_enabled) are \
      reachable; ops_center's own DB is never queryable. The query must be a \
      single SELECT / WITH…SELECT / EXPLAIN statement; it runs as a restricted \
      read-only role inside a read-only transaction with a 5s timeout, and the \
      result is capped (default 100 rows, max 1000). Returns %{columns, rows, \
      row_count, truncated} or %{error}. Use for ad-hoc inspection of a project's \
      data — never for writes (they are rejected by the database).
      """

      argument :project, :string do
        allow_nil? false

        description "Project slug whose database to query (e.g. \"example_app\"). Must be agent_query_enabled."
      end

      argument :sql, :string do
        allow_nil? false

        description "A single read-only statement: SELECT, WITH…SELECT, or EXPLAIN. No writes, no multiple statements."
      end

      argument :params, {:array, :string} do
        allow_nil? true

        description "Optional positional parameters for $1, $2, … (text values). Prefer these over string-concatenating values into the SQL."
      end

      argument :limit, :integer do
        allow_nil? true
        description "Max rows to return (default #{@default_limit}, hard cap #{@max_limit})."
      end

      run fn input, context ->
        args = input.arguments
        {:ok, run_query(args.project, args.sql, args[:params] || [], args[:limit], context.actor)}
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      # Reads live tenant data (B-531). A caller tagged with a db_query_group is
      # confined to that mission group (overriding admin); an untagged caller gets
      # the default admin-or-member rule. This is the sole gate — enforced here,
      # not by omission from the tool list (same posture as FleetControl writes).
      authorize_if OpsCenter.Domain.ProjectQuery.Checks.DbQueryAccess
    end
  end

  # --- guard + delegate --------------------------------------------------------

  defp run_query(project, sql, params, limit, actor) do
    limit = normalize_limit(limit)
    started = System.monotonic_time(:millisecond)

    result =
      case guard_sql(sql, limit) do
        {:ok, final_sql} ->
          case Broker.run(project, final_sql, params: params, limit: limit) do
            {:ok, res} -> stringify(res)
            {:error, reason} -> %{"error" => error_message(reason)}
          end

        {:error, reason} ->
          %{"error" => error_message(reason)}
      end

    audit(project, sql, result, System.monotonic_time(:millisecond) - started, actor)
    result
  end

  # Best-effort audit — never let a logging failure break the query path.
  defp audit(project, sql, result, duration_ms, actor) do
    {outcome, reason} =
      case result do
        %{"error" => msg} -> {:error, msg}
        _ -> {:ok, nil}
      end

    QueryAudit.record(
      project,
      String.slice(sql, 0, @sql_audit_max),
      outcome,
      result["row_count"],
      result["truncated"] || false,
      duration_ms,
      reason,
      actor && Map.get(actor, :id),
      actor && Map.get(actor, :email),
      authorize?: false
    )
  rescue
    e -> Logger.warning("QueryAudit write failed for #{project}: #{Exception.message(e)}")
  end

  defp normalize_limit(n) when is_integer(n) and n > 0, do: min(n, @max_limit)
  defp normalize_limit(_), do: @default_limit

  # Early rejection only (NOT the fence). Accept a single SELECT / WITH / EXPLAIN;
  # bound row count at the DB by wrapping in a LIMIT subquery so a huge SELECT
  # can't stream every row into memory before the app-side cap.
  defp guard_sql(sql, limit) do
    trimmed = sql |> String.trim() |> String.trim_trailing(";") |> String.trim()

    cond do
      trimmed == "" ->
        {:error, :empty_sql}

      # After stripping one trailing ";", any remaining ";" means multiple
      # statements (conservative — also rejects ";" inside string literals).
      String.contains?(trimmed, ";") ->
        {:error, :multiple_statements}

      Regex.match?(~r/^explain\b/i, trimmed) ->
        # EXPLAIN output is small; don't wrap it.
        {:ok, trimmed}

      Regex.match?(~r/^(select|with)\b/i, trimmed) ->
        # Newline around the inner SQL so a trailing line comment (`-- …`) in the
        # user query can't comment out the wrapper's LIMIT clause.
        {:ok, "SELECT * FROM (\n#{trimmed}\n) AS _agent_q LIMIT #{limit}"}

      true ->
        {:error, :not_read_only}
    end
  end

  # --- JSON-safe shaping -------------------------------------------------------

  # B-1471 (SEC-12): the advertised 1 MB cap is enforced HERE, on the exact
  # response encoding — every cell has passed cell/1, so Jason.encode!/1 is
  # total — not only on the broker's Erlang-term approximation. Rows that no
  # longer fit are dropped (a single oversized first row included) and
  # `truncated` reflects it.
  @max_result_bytes 1_000_000

  defp stringify(%{columns: columns, rows: rows} = result) do
    normalized = Enum.map(rows, fn row -> Enum.map(row, &cell/1) end)
    {kept, byte_truncated?} = cap_rows(normalized)

    %{
      "columns" => columns,
      "rows" => kept,
      "row_count" => length(kept),
      "truncated" => result.truncated or byte_truncated? or length(normalized) > length(kept)
    }
  end

  @doc false
  def cap_rows(rows) do
    {kept_rev, _bytes, truncated?} =
      Enum.reduce(rows, {[], 0, false}, fn row, {acc, bytes, truncated?} ->
        row_bytes = byte_size(Jason.encode!(row))

        if bytes + row_bytes > @max_result_bytes do
          {acc, bytes, true}
        else
          {[row | acc], bytes + row_bytes, truncated?}
        end
      end)

    {Enum.reverse(kept_rev), truncated?}
  end

  # Postgres returns Elixir terms (Decimal, Date, bytea binaries, Postgrex.INET,
  # …) that are not all JSON-encodable; normalize each cell so the MCP serializer
  # never chokes. Public for tests (B-615) — a pure, DB-free normalizer.
  @doc false
  def cell(v) do
    cond do
      is_nil(v) -> nil
      is_number(v) or is_boolean(v) -> v
      is_binary(v) -> if String.valid?(v), do: v, else: Base.encode64(v)
      is_struct(v, Date) -> Date.to_iso8601(v)
      is_struct(v, DateTime) -> DateTime.to_iso8601(v)
      is_struct(v, NaiveDateTime) -> NaiveDateTime.to_iso8601(v)
      is_struct(v, Time) -> Time.to_iso8601(v)
      is_struct(v, Decimal) -> to_string(v)
      is_struct(v, Postgrex.INET) -> format_inet(v)
      is_struct(v, Postgrex.Range) -> format_range(v)
      is_list(v) -> Enum.map(v, &cell/1)
      # A struct passes is_map/1 but is NOT Enumerable, so it must be excluded
      # from the map branch — else Map.new/2 raises Protocol.UndefinedError and
      # 500s the whole query (B-615). jsonb decodes to a plain (non-struct) map.
      is_map(v) and not is_struct(v) -> Map.new(v, fn {k, val} -> {to_string(k), cell(val)} end)
      # Any other Postgrex struct (Interval, Lexeme/tsvector, MACADDR, …): never
      # let an unhandled type 500 the query — fall back to a readable string.
      is_struct(v) -> inspect(v)
      true -> inspect(v)
    end
  end

  # inet/cidr → "10.0.0.1" / "10.0.0.0/24" (handles IPv4 + IPv6 via :inet.ntoa).
  defp format_inet(%Postgrex.INET{address: address, netmask: netmask}) do
    base =
      case :inet.ntoa(address) do
        {:error, _} -> inspect(address)
        chars -> List.to_string(chars)
      end

    if netmask, do: "#{base}/#{netmask}", else: base
  end

  # range → "[1,5)" with inclusivity brackets; unbounded/empty edges render blank.
  defp format_range(%Postgrex.Range{
         lower: lower,
         upper: upper,
         lower_inclusive: lower_inclusive,
         upper_inclusive: upper_inclusive
       }) do
    left = if lower_inclusive, do: "[", else: "("
    right = if upper_inclusive, do: "]", else: ")"
    "#{left}#{range_bound(lower)},#{range_bound(upper)}#{right}"
  end

  defp range_bound(bound) when bound in [nil, :unbound, :empty], do: ""
  defp range_bound(bound), do: to_string(cell(bound))

  # --- error messages ----------------------------------------------------------

  defp error_message(:empty_sql), do: "Empty query."

  defp error_message(:multiple_statements), do: "Only a single statement is allowed (found a ';')."

  defp error_message(:not_read_only),
    do: "Only read-only queries are allowed: the statement must be a SELECT, WITH…SELECT, or EXPLAIN."

  defp error_message(:forbidden_project), do: "This project's database is not queryable (control-plane database)."

  defp error_message(:not_enabled),
    do: "This project is not enabled for agent DB queries (set Project.agent_query_enabled)."

  defp error_message(:unknown_project), do: "No such project."
  defp error_message(:no_database), do: "Project has no database configured."

  defp error_message(:no_ro_credential),
    do:
      "No read-only query credential is stored for this project. An operator runs mix ops_center.project_query.ro_credential."

  defp error_message({:sql_error, _code, message}), do: "SQL error: #{message}"
  defp error_message({:sql_error, message}), do: "SQL error: #{message}"

  defp error_message({:connect_failed, reason}), do: "Could not connect to the project DB: #{reason}"

  defp error_message({:txn_failed, reason}), do: "Query transaction failed: #{reason}"
  defp error_message(other), do: "Query failed: #{inspect(other)}"
end

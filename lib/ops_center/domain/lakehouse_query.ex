defmodule OpsCenter.Domain.LakehouseQuery do
  @moduledoc """
  MCP surface for bounded read-only lakehouse SQL (B-5133, slice 2).

  A data-layer-less Ash resource (the `ProjectQuery` pattern) exposing
  one generic action, `lakehouse_query`. It performs no execution
  itself: `OpsCenter.Infrastructure.LakehouseQuery` brokers the call to
  the project's own admin MCP endpoint, where mark_mesh validates the
  SQL (SELECT-only, placeholders only), routes it to a duckdb-capable
  node via ComputeRpc and caps time/rows. Access is decided by
  `DbQueryAccess` against the `project` argument, exactly as
  `run_project_query` — a `db_query_group`-tagged caller stays confined
  to its mission group, an untagged admin or project member passes, and
  only `agent_query_enabled` projects are reachable. The broker
  additionally supports only `mark_mesh` today.

  Every call — success or failure — writes one `QueryAudit` row, the
  same append-only trail as DB queries (the SQL text is the caller's own
  input, truncated; no result values are stored).
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Domain.ProjectQuery.Checks.DbQueryAccess
  alias OpsCenter.Domain.QueryAudit
  alias OpsCenter.Infrastructure.LakehouseQuery, as: Broker

  require Logger

  @sql_audit_max 2_000

  actions do
    action :lakehouse_query, :map do
      description """
      Run ONE bounded, read-only SELECT against a project's lakehouse corpus, \
      addressed by slug + ISO-2 jurisdiction. Write SQL against the {silver} \
      and {gold} placeholders (the jurisdiction's live Silver and current \
      committed Gold relations, resolved server-side): e.g. \
      "SELECT count(*) AS n FROM {silver}" or a doc_id counterpart \
      anti-join. Single SELECT/WITH statement only — mark_mesh enforces \
      SELECT-only, no comments, no direct file access, a clamped timeout \
      (default 120s, max 600s) and a row cap (default 1000, max 5000), and \
      executes on a duckdb-capable node. Returns %{rows, row_count, \
      truncated, executed_on, jurisdiction} or %{error}. Only mark_mesh is \
      supported today, and only when the project is agent-query enabled and \
      its lakehouse-query service credential is stored. Every call is \
      audit-logged.
      """

      argument :project, :string do
        allow_nil? false

        description "Project slug whose lakehouse to query. Only \"mark_mesh\" is supported today."
      end

      argument :jurisdiction, :string do
        allow_nil? false

        description "ISO-2 jurisdiction code (`nz`, `es`, `us`)."
      end

      argument :sql, :string do
        allow_nil? false

        description "A single SELECT/WITH statement using {silver} and/or {gold} placeholders."
      end

      argument :timeout_ms, :integer do
        allow_nil? true
        description "Query time budget in ms (default 120000, clamped to [1000, 600000])."
      end

      argument :max_rows, :integer do
        allow_nil? true
        description "Max rows to return (default 1000, hard cap 5000)."
      end

      run fn input, context ->
        args = input.arguments

        {:ok,
         run_query(
           args.project,
           args.jurisdiction,
           args.sql,
           args[:timeout_ms],
           args[:max_rows],
           context.actor
         )}
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      # Same gate as run_project_query: reads live corpus data, so a
      # db_query_group-tagged caller is confined to its mission group and
      # everyone else needs admin or project membership (B-531).
      authorize_if DbQueryAccess
    end
  end

  # --- broker + audit --------------------------------------------------------

  defp run_query(project, jurisdiction, sql, timeout_ms, max_rows, actor) do
    started = System.monotonic_time(:millisecond)

    result =
      case Broker.run(project, jurisdiction, sql, timeout_ms: timeout_ms, max_rows: max_rows) do
        {:ok, payload} -> payload
        {:error, reason} -> %{"error" => error_message(reason)}
      end

    audit(project, sql, result, System.monotonic_time(:millisecond) - started, actor)
    result
  end

  # Best-effort audit — never let a logging failure break the query path
  # (mirrors ProjectQuery.audit/5).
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

  # --- error messages ----------------------------------------------------------

  defp error_message(:unsupported_project), do: "Lakehouse queries are supported only for mark_mesh today."

  defp error_message(:unknown_project), do: "No such project."

  defp error_message(:not_enabled), do: "This project is not enabled for agent queries (set Project.agent_query_enabled)."

  defp error_message(:no_domain), do: "Project has no domain configured for its MCP endpoint."

  defp error_message(:no_lakehouse_query_credential),
    do:
      "No lakehouse-query service credential is stored for this project " <>
        "(service lakehouse_query). An operator stores the mark_mesh service key there."

  defp error_message({:upstream_http, status}), do: "The project's lakehouse endpoint returned HTTP #{status}."

  defp error_message({:upstream_error, message}), do: "Lakehouse query refused upstream: #{message}"

  defp error_message(:upstream_unreadable), do: "The project's lakehouse endpoint returned an unreadable response."

  defp error_message({:connect_failed, reason}), do: "Could not reach the project's lakehouse endpoint: #{reason}"

  defp error_message({:project_lookup_failed, reason}), do: "Project lookup failed: #{inspect(reason, limit: 4)}"

  defp error_message(other), do: "Lakehouse query failed: #{inspect(other, limit: 6)}"
end

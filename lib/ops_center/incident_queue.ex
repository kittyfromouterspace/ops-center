defmodule OpsCenter.IncidentQueue do
  @moduledoc """
  The series-grouped incident review queue (2026-12-10).

  The `incidents` table stores episodes; a review backlog is a list of
  *stories*. 208 alerts produced 1,064 draft rows before phase 0, and offset
  paging over that table returned the same series dozens of times. This module
  is the read side of the fix: one row per `series_key`, a keyset cursor, and a
  separate detail read for the episode history.

  ## Why raw SQL

  This is a `GROUP BY` with first/last-per-group, an anchor election and a
  keyset cursor — not a prompt and not something Ash expresses better than
  Postgres. All user input is parameterised; only the shape of the WHERE clause
  varies. The resource-level action authorization still runs (the action is a
  generic action on `OpsCenter.Domain.Incident`), so the tool is only reachable
  by an authenticated MCP actor.

  ## Cursor

  `draft_count DESC, series_key ASC` is the sort. The cursor is
  `"<draft_count>|<series_key>"` and encodes exactly that position, so rows
  whose count is stable are never skipped and never served twice. A series
  whose count changes mid-walk moves in the order (its sort key changed), so a
  long walk de-duplicates by `series_key`; a review run only takes one page.
  """

  alias OpsCenter.Incidents
  alias OpsCenter.Repo

  @default_limit 10
  @max_limit 25
  @default_detail_limit 20
  @max_detail_limit 50

  @since_units %{"m" => 60, "h" => 3600, "d" => 86_400, "w" => 604_800}

  @doc "Default queue page size."
  def default_limit, do: @default_limit

  @doc "Largest queue page a caller may ask for."
  def max_limit, do: @max_limit

  @doc """
  One page of unwritten (or, on request, anchored) series, worst-first.
  """
  # The SQL string is assembled in `queue_sql/4`: only the SHAPE of the WHERE
  # clause varies (fixed clause strings selected by boolean flags), and every
  # input is a `$n` parameter — including the cursor. Sobelow sees a query
  # built in a variable; that is the point, not a risk.
  # sobelow_skip ["SQL.Query"]
  def queue(args) when is_map(args) do
    with {:ok, limit} <- clamp(args[:limit], @default_limit, @max_limit),
         {:ok, cursor} <- parse_cursor(args[:cursor]),
         {:ok, since} <- parse_since(args[:since]) do
      query = queue_sql(args, cursor, since, limit)
      %{rows: rows} = Repo.query!(query.sql, query.params)

      has_more = length(rows) > limit
      rows = if has_more, do: Enum.take(rows, limit), else: rows
      {remaining_series, remaining_drafts} = remaining(rows)

      series =
        Enum.map(rows, fn row ->
          [
            series_key,
            rule_module,
            scope_key,
            draft_count,
            episode_count,
            first_opened_at,
            last_opened_at,
            severity_peak,
            project_slug,
            category,
            primary_id,
            anchor_id,
            state,
            recurrence_count,
            last_recurred_at,
            primary_reviewed_by_kind,
            primary_reviewed_at,
            _remaining_series,
            _remaining_drafts
          ] = row

          %{
            "series_key" => series_key,
            "rule_module" => rule_module,
            "rule" => short_rule(rule_module),
            "scope_key" => scope_key,
            "draft_count" => draft_count,
            "episode_count" => episode_count,
            "first_opened_at" => iso(first_opened_at),
            "last_opened_at" => iso(last_opened_at),
            "severity_peak" => severity_peak,
            "project_slug" => project_slug,
            "category" => category,
            "primary_incident_id" => primary_id,
            "anchor_id" => anchor_id,
            "state" => state,
            "recurrence_count" => recurrence_count,
            "last_recurred_at" => iso(last_recurred_at),
            # An agent shadow review already sits on the primary draft: the
            # series is still unwritten, but re-reviewing it blind would
            # overwrite a human's pending Gate A read.
            "agent_reviewed" => primary_reviewed_by_kind == "agent" and not is_nil(primary_reviewed_at),
            "primary_reviewed_at" => iso(primary_reviewed_at)
          }
        end)

      last = List.last(rows)
      gate_b = Incidents.gate_b_status()

      {:ok,
       %{
         "rows" => series,
         "returned" => length(series),
         "limit" => limit,
         "has_more" => has_more,
         "next_cursor" => if(has_more and last, do: encode_cursor(last)),
         "remaining_series" => remaining_series,
         "remaining_drafts" => remaining_drafts,
         "gate_b_clean_count" => gate_b.clean_count,
         "gate_b_required" => gate_b.required,
         "gate_b_open" => gate_b.open?,
         "ungrouped_drafts" => ungrouped_drafts(),
         "sort" => "draft_count desc, series_key asc"
       }}
    end
  end

  @doc """
  One series: identity, anchor/recurrence state, and the newest `limit`
  episode summaries (never their markdown), plus the current primary draft.
  """
  def detail(args) when is_map(args) do
    series_key = args[:series_key]

    with {:ok, limit} <- clamp(args[:limit], @default_detail_limit, @max_detail_limit) do
      summary = series_summary(series_key)

      if summary.episode_count == 0 do
        {:error, "unknown series_key #{inspect(series_key)}"}
      else
        anchor = anchor_summary(series_key)
        episodes = episodes(series_key, limit)
        primary = primary_draft(series_key)

        {:ok,
         %{
           "series_key" => series_key,
           "rule_module" => summary.rule_module,
           "rule" => short_rule(summary.rule_module),
           "scope_key" => summary.scope_key,
           "project_slug" => summary.project_slug,
           "category" => summary.category,
           "state" => anchor.state,
           "anchor_id" => anchor.id,
           "recurrence_count" => anchor.recurrence_count,
           "last_recurred_at" => anchor.last_recurred_at,
           "draft_count" => summary.draft_count,
           "episode_count" => summary.episode_count,
           "first_opened_at" => iso(summary.first_opened_at),
           "last_opened_at" => iso(summary.last_opened_at),
           "severity_peak" => summary.severity_peak,
           "primary_incident_id" => (primary && primary.id) || anchor.id,
           "primary_reviewed_by_kind" => primary && primary.reviewed_by_kind,
           "primary_reviewed_at" => primary && iso(primary.reviewed_at),
           "primary_draft_markdown" => primary && primary.draft_markdown,
           "episodes" => episodes.rows,
           "returned" => length(episodes.rows),
           "limit" => limit,
           "has_more" => episodes.has_more
         }}
      end
    end
  end

  # --- queue query ---------------------------------------------------------

  defp queue_sql(args, cursor, since, limit) do
    {clauses, params} =
      {[], []}
      |> maybe_where(not truthy?(args[:include_anchored]), "a.id IS NULL")
      |> maybe_where(is_integer(args[:min_drafts]), "g.draft_count >= ?", [args[:min_drafts]])
      |> maybe_where(is_binary(args[:rule]) and args[:rule] != "", rule_clause(), [
        args[:rule],
        args[:rule],
        args[:rule]
      ])
      |> maybe_where(
        is_binary(args[:project]) and args[:project] != "",
        "COALESCE(d.project_slug, a.project_slug) = ?",
        [args[:project]]
      )
      |> maybe_where(
        args[:category] not in [nil, ""],
        "COALESCE(d.category, a.category)::text = ?",
        [to_string(args[:category])]
      )
      |> maybe_where(not is_nil(since), "g.last_opened_at >= ?", [since])
      |> maybe_where(
        not is_nil(cursor),
        "(g.draft_count < ? OR (g.draft_count = ? AND g.series_key > ?))",
        cursor_params(cursor)
      )

    params = params ++ [limit + 1]
    where = if clauses == [], do: "", else: "WHERE " <> Enum.join(clauses, " AND ")

    sql = """
    WITH scoped AS (
      SELECT i.id, i.alert_id, i.opened_at, i.status, i.rule_module, i.scope_key,
             i.series_key, i.severity_peak, i.category, i.discarded_reason,
             i.reviewed_by_kind,
             i.recurrence_count, i.last_recurred_at, i.published_at,
             i.reviewed_at, i.inserted_at, p.slug AS project_slug
      FROM incidents i
      LEFT JOIN projects p ON p.id = i.project_id
      WHERE i.series_key IS NOT NULL
    ),
    anchors AS (
      SELECT DISTINCT ON (series_key)
        series_key, id, status, recurrence_count, last_recurred_at,
        project_slug, category
      FROM scoped
      WHERE status = 'published'
         OR (status = 'discarded'
             AND (discarded_reason IS NULL
                  OR discarded_reason NOT IN ('duplicate_episode', 'superseded', 'recurred')))
      ORDER BY series_key,
               (status = 'published') DESC,
               COALESCE(published_at, reviewed_at, opened_at) ASC,
               opened_at ASC,
               id ASC
    ),
    latest_drafts AS (
      SELECT DISTINCT ON (series_key)
        series_key, id, opened_at, project_slug, category, reviewed_by_kind, reviewed_at
      FROM scoped
      WHERE status = 'draft'
      ORDER BY series_key, opened_at DESC, inserted_at DESC, id DESC
    ),
    grouped AS (
      SELECT
        s.series_key,
        min(s.rule_module) AS rule_module,
        min(s.scope_key) AS scope_key,
        count(*) FILTER (WHERE s.status = 'draft') AS draft_count,
        count(*) AS episode_count,
        min(s.opened_at) AS first_opened_at,
        max(s.opened_at) AS last_opened_at,
        CASE
          WHEN bool_or(s.severity_peak = 'critical') THEN 'critical'
          WHEN bool_or(s.severity_peak = 'warning') THEN 'warning'
        END AS severity_peak
      FROM scoped s
      GROUP BY s.series_key
    )
    SELECT
      g.series_key,
      g.rule_module,
      g.scope_key,
      g.draft_count,
      g.episode_count,
      g.first_opened_at,
      g.last_opened_at,
      g.severity_peak,
      COALESCE(d.project_slug, a.project_slug) AS project_slug,
      COALESCE(d.category, a.category)::text AS category,
      COALESCE(d.id, a.id)::text AS primary_incident_id,
      a.id::text AS anchor_id,
      CASE
        WHEN a.id IS NULL THEN 'unwritten'
        WHEN a.status = 'published' THEN 'published'
        ELSE 'dismissed'
      END AS state,
      COALESCE(a.recurrence_count, 0) AS recurrence_count,
      a.last_recurred_at,
      d.reviewed_by_kind,
      d.reviewed_at,
      count(*) OVER () AS remaining_series,
      COALESCE(sum(g.draft_count) OVER (), 0)::bigint AS remaining_drafts
    FROM grouped g
    LEFT JOIN anchors a ON a.series_key = g.series_key
    LEFT JOIN latest_drafts d ON d.series_key = g.series_key
    #{where}
    ORDER BY g.draft_count DESC, g.series_key ASC
    LIMIT ?
    """

    # Clauses are assembled with `?` because the ORDER of parameters and the
    # ORDER of placeholders are the same list; Postgrex itself only speaks
    # `$n`, so number them once at the end.
    %{sql: bind(sql), params: params}
  end

  defp bind(sql) do
    parts = String.split(sql, "?")
    last = List.last(parts)

    {head, _} =
      parts
      |> Enum.drop(-1)
      |> Enum.map_reduce(1, fn part, n -> {part <> "$" <> Integer.to_string(n), n + 1} end)

    Enum.join(head) <> last
  end

  defp rule_clause do
    # Accept the full module ("Elixir.OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh")
    # or the short name a human/LLM naturally copies from the row. A suffix match
    # is deliberate: `LIKE '%' || rule` would let `_` and `%` in the input change
    # the match, and a rule name is not a pattern.
    "(g.rule_module = ? OR right(g.rule_module, length(?) + 1) = '.' || ?)"
  end

  defp maybe_where(acc, condition, clause), do: maybe_where(acc, condition, clause, [])

  defp maybe_where({clauses, params}, false, _clause, _extra), do: {clauses, params}

  defp maybe_where({clauses, params}, true, clause, extra), do: {clauses ++ [clause], params ++ extra}

  defp cursor_params(nil), do: []
  defp cursor_params(cursor), do: [cursor.count, cursor.count, cursor.series_key]

  defp remaining([]), do: {0, 0}

  defp remaining([row | _]) do
    {Enum.at(row, 17), Enum.at(row, 18)}
  end

  # --- detail queries ------------------------------------------------------

  defp series_summary(series_key) do
    %{
      rows: [
        [
          draft_count,
          episode_count,
          first_opened_at,
          last_opened_at,
          rule_module,
          scope_key,
          project_slug,
          category,
          severity_peak
        ]
      ]
    } =
      Repo.query!(
        """
        SELECT
          count(*) FILTER (WHERE i.status = 'draft'),
          count(*),
          min(i.opened_at),
          max(i.opened_at),
          min(i.rule_module),
          min(i.scope_key),
          (array_agg(p.slug ORDER BY i.opened_at DESC) FILTER (WHERE p.slug IS NOT NULL))[1],
          (array_agg(i.category::text ORDER BY i.opened_at DESC) FILTER (WHERE i.category IS NOT NULL))[1],
          CASE
            WHEN bool_or(i.severity_peak = 'critical') THEN 'critical'
            WHEN bool_or(i.severity_peak = 'warning') THEN 'warning'
          END
        FROM incidents i
        LEFT JOIN projects p ON p.id = i.project_id
        WHERE i.series_key = $1
        """,
        [series_key]
      )

    %{
      draft_count: draft_count,
      episode_count: episode_count,
      first_opened_at: first_opened_at,
      last_opened_at: last_opened_at,
      rule_module: rule_module,
      scope_key: scope_key,
      project_slug: project_slug,
      category: category,
      severity_peak: severity_peak
    }
  end

  defp anchor_summary(series_key) do
    case Incidents.anchor(series_key) do
      {:ok, anchor} ->
        %{
          id: anchor.id,
          state: if(anchor.status == :published, do: "published", else: "dismissed"),
          recurrence_count: anchor.recurrence_count,
          last_recurred_at: iso(anchor.last_recurred_at)
        }

      :none ->
        %{id: nil, state: "unwritten", recurrence_count: 0, last_recurred_at: nil}
    end
  end

  defp episodes(series_key, limit) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT
          i.id::text,
          i.alert_id::text,
          i.status::text,
          i.opened_at,
          i.resolved_at,
          i.mttr_seconds,
          i.severity_peak::text,
          i.category::text,
          COALESCE(length(i.draft_markdown), 0),
          i.discarded_reason,
          i.superseded_by_id::text,
          p.slug,
          (SELECT count(*) FROM alert_notifications n
           WHERE n.alert_id = i.alert_id AND n.notification_type = 'alert_fired'
             AND (i.opened_at IS NULL
                  OR COALESCE(n.sent_at, n.inserted_at) >= i.opened_at)
             AND (i.resolved_at IS NULL
                  OR COALESCE(n.sent_at, n.inserted_at) <= i.resolved_at)),
          (SELECT count(*) FROM alert_notifications n
           WHERE n.alert_id = i.alert_id AND n.notification_type = 'alert_resolved'
             AND (i.opened_at IS NULL
                  OR COALESCE(n.sent_at, n.inserted_at) >= i.opened_at)
             AND (i.resolved_at IS NULL
                  OR COALESCE(n.sent_at, n.inserted_at) <= i.resolved_at))
        FROM incidents i
        LEFT JOIN projects p ON p.id = i.project_id
        WHERE i.series_key = $1
        ORDER BY i.opened_at DESC, i.inserted_at DESC, i.id DESC
        LIMIT $2
        """,
        [series_key, limit + 1]
      )

    {kept, rest} = Enum.split(rows, limit)

    episode_rows =
      Enum.map(kept, fn [
                          id,
                          alert_id,
                          status,
                          opened_at,
                          resolved_at,
                          mttr_seconds,
                          severity_peak,
                          category,
                          markdown_bytes,
                          discarded_reason,
                          superseded_by_id,
                          project_slug,
                          fired,
                          resolved
                        ] ->
        %{
          "incident_id" => id,
          "alert_id" => alert_id,
          "status" => status,
          "opened_at" => iso(opened_at),
          "resolved_at" => iso(resolved_at),
          "mttr_seconds" => mttr_seconds,
          "severity_peak" => severity_peak,
          "category" => category,
          "payload_bytes" => nil,
          "draft_markdown_bytes" => markdown_bytes,
          "discarded_reason" => discarded_reason,
          "superseded_by_id" => superseded_by_id,
          "project_slug" => project_slug,
          "notifications" => %{"fired" => fired, "resolved" => resolved}
        }
      end)

    %{rows: episode_rows, has_more: rest != []}
  end

  defp primary_draft(series_key) do
    case Repo.query!(
           """
           SELECT id::text, draft_markdown, reviewed_by_kind::text, reviewed_at
           FROM incidents
           WHERE series_key = $1 AND status = 'draft'
           ORDER BY opened_at DESC, inserted_at DESC, id DESC
           LIMIT 1
           """,
           [series_key]
         ) do
      %{rows: [[id, markdown, reviewed_by_kind, reviewed_at]]} ->
        %{
          id: id,
          draft_markdown: markdown,
          reviewed_by_kind: reviewed_by_kind,
          reviewed_at: reviewed_at
        }

      _ ->
        nil
    end
  end

  # --- predicates / params -------------------------------------------------

  defp ungrouped_drafts do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM incidents WHERE series_key IS NULL AND status = 'draft'")

    count
  end

  defp clamp(nil, default, _max), do: {:ok, default}

  defp clamp(limit, _default, max) when is_integer(limit) and limit > 0, do: {:ok, min(limit, max)}

  defp clamp(_limit, default, _max), do: {:ok, default}

  defp parse_cursor(nil), do: {:ok, nil}
  defp parse_cursor(""), do: {:ok, nil}

  defp parse_cursor(cursor) when is_binary(cursor) do
    case String.split(cursor, "|", parts: 2) do
      [count, series_key] when series_key != "" ->
        case Integer.parse(count) do
          {value, ""} when value >= 0 -> {:ok, %{count: value, series_key: series_key}}
          _ -> {:error, "cursor must look like \"<draft_count>|<series_key>\""}
        end

      _ ->
        {:error, "cursor must look like \"<draft_count>|<series_key>\""}
    end
  end

  defp parse_cursor(_), do: {:error, "cursor must be a string"}

  defp encode_cursor(row) do
    draft_count = Enum.at(row, 3)
    series_key = Enum.at(row, 0)
    "#{draft_count}|#{series_key}"
  end

  defp parse_since(nil), do: {:ok, nil}
  defp parse_since(""), do: {:ok, nil}

  defp parse_since(since) when is_binary(since) do
    with %{"n" => n, "unit" => unit} <-
           Regex.named_captures(~r/^\s*(?<n>\d+)\s*(?<unit>[mhdw])\s*$/i, since),
         {count, ""} <- Integer.parse(n),
         seconds when is_integer(seconds) <- @since_units[String.downcase(unit)] do
      cutoff =
        DateTime.utc_now()
        |> DateTime.shift(second: -count * seconds)
        |> DateTime.to_naive()

      {:ok, cutoff}
    else
      _ ->
        {:error, "could not parse since=#{inspect(since)} — use a duration like \"30m\", \"24h\", \"7d\" or \"2w\""}
    end
  end

  defp parse_since(_), do: {:error, "since must be a duration string"}

  defp truthy?(value), do: value in [true, "true", 1, "1"]

  defp short_rule(nil), do: nil

  defp short_rule(rule) do
    rule |> String.split(".") |> List.last()
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp iso(%NaiveDateTime{} = dt),
    do: dt |> DateTime.from_naive!("Etc/UTC") |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end

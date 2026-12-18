defmodule OpsCenter.Traffic.Store do
  @moduledoc """
  B-3237: reads and writes of the traffic rollup tables (migration
  `B3237TrafficRollups`). Plain SQL — these tables are partitioned, which Ash
  resources cannot model, and every access is a bulk write or an aggregate read.

  Three grains share one row shape (see `OpsCenter.Traffic.Aggregate`):

    * `traffic_5m` — written by the 5-minute rollup, one bucket at a time.
      A bucket is REPLACED, never added to, so re-collecting it (late log
      lines, a retry) cannot double count.
    * `traffic_hourly` / `traffic_daily` — FOLDED in SQL from the grain below.
      Counts and `time_ms` are exact sums; `p50_ms`/`p95_ms` are the
      request-weighted mean of the finer grain's percentiles (an approximation,
      said so on the pages); `uniques` comes from `traffic_visitors`, so it is
      exact for the hour/day — which is why a fold refuses a bucket older than
      the visitor retention instead of overwriting a good count with 0.

  Partitions: `traffic_5m` by day, `traffic_hourly` by month, each with a
  DEFAULT partition. `ensure_partitions/1` creates the real ones a few days /
  a month ahead (cheap while the default is empty); `drop_expired/1` drops
  whole partitions past retention.
  """

  alias OpsCenter.Repo

  require Logger

  @fleet "_fleet"
  @five_min_days 35
  @hourly_months 13
  @visitor_hours 48

  @columns ~w(project_slug bucket kind key requests bytes s2xx s3xx s4xx s5xx time_ms p50_ms p95_ms uniques partial)a

  @tables %{five_min: "traffic_5m", hourly: "traffic_hourly", daily: "traffic_daily"}

  @doc "The table for a grain."
  @spec table(:five_min | :hourly | :daily) :: String.t()
  def table(grain), do: Map.fetch!(@tables, grain)

  @doc "Hours `traffic_visitors` rows are kept (and how far back a fold may go)."
  def visitor_retention_hours, do: @visitor_hours

  # --- writes ------------------------------------------------------------------

  @doc """
  Replace the 5-minute bucket `bucket` with `rows`, and record its visitors.
  One transaction: a reader sees the old bucket or the new one, never half.
  """
  @spec replace_bucket(DateTime.t(), [map()], [map()]) :: :ok | {:error, term()}
  def replace_bucket(%DateTime{} = bucket, rows, visitors) do
    bucket = usec(bucket)

    fn ->
      Repo.query!("DELETE FROM traffic_5m WHERE bucket = $1", [bucket])
      insert_rows("traffic_5m", rows)

      visitors
      |> Enum.map(&%{&1 | hour: usec(&1.hour)})
      |> Enum.chunk_every(2_000)
      |> Enum.each(&Repo.insert_all("traffic_visitors", &1, on_conflict: :nothing))
    end
    |> Repo.transaction()
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert_rows(table, rows) do
    rows
    |> Enum.map(&(&1 |> Map.take(@columns) |> Map.update!(:bucket, fn b -> usec(b) end)))
    |> Enum.chunk_every(1_000)
    |> Enum.each(&Repo.insert_all(table, &1))
  end

  @doc """
  Fold the hour starting at `hour` from `traffic_5m` into `traffic_hourly`
  (replacing that hour). `{:error, :beyond_visitor_retention}` for an hour
  whose visitor ids have been pruned.
  """
  @spec fold_hour(DateTime.t(), DateTime.t()) :: :ok | {:error, term()}
  def fold_hour(%DateTime{} = hour, now \\ DateTime.utc_now()) do
    fold(:hourly, hour, DateTime.shift(hour, hour: 1), 12, 50, now)
  end

  @doc "Fold the UTC day starting at `day` from `traffic_hourly` into `traffic_daily`."
  @spec fold_day(DateTime.t(), DateTime.t()) :: :ok | {:error, term()}
  def fold_day(%DateTime{} = day, now \\ DateTime.utc_now()) do
    fold(:daily, day, DateTime.shift(day, day: 1), 24, 100, now)
  end

  defp fold(grain, from, to, expected_children, top_n, now) do
    if DateTime.diff(now, to, :hour) > @visitor_hours - 1 do
      {:error, :beyond_visitor_retention}
    else
      do_fold(grain, usec(from), usec(to), expected_children, top_n)
    end
  end

  # Interpolated: the target/source TABLE names only, from `table/1`'s fixed
  # map; every value is a $n parameter.
  # sobelow_skip ["SQL.Query"]
  defp do_fold(grain, from, to, expected_children, top_n) do
    target = table(grain)
    source = if grain == :hourly, do: "traffic_5m", else: "traffic_hourly"

    fn ->
      Repo.query!("DELETE FROM #{target} WHERE bucket = $1", [from])

      %{rows: [[children, any_partial, lines]]} =
        Repo.query!(
          "SELECT count(*), coalesce(bool_or(partial OR key = 'partial'), false), coalesce(sum(requests), 0) " <>
            "FROM #{source} WHERE bucket >= $1 AND bucket < $2 AND project_slug = $3 AND kind = 'run'",
          [from, to, @fleet]
        )

      partial = any_partial or children < expected_children
      # sum(bigint) comes back as numeric → Decimal; the run row stores an integer.
      lines = to_int(lines)

      Repo.query!(
        """
        WITH src AS (
          SELECT project_slug, kind, key,
                 sum(requests) AS requests, sum(bytes) AS bytes,
                 sum(s2xx) AS s2xx, sum(s3xx) AS s3xx, sum(s4xx) AS s4xx, sum(s5xx) AS s5xx,
                 sum(time_ms) AS time_ms,
                 (sum(p50_ms::bigint * requests) FILTER (WHERE p50_ms IS NOT NULL)
                   / nullif(sum(requests) FILTER (WHERE p50_ms IS NOT NULL), 0))::integer AS p50_ms,
                 (sum(p95_ms::bigint * requests) FILTER (WHERE p95_ms IS NOT NULL)
                   / nullif(sum(requests) FILTER (WHERE p95_ms IS NOT NULL), 0))::integer AS p95_ms
          FROM #{source}
          WHERE bucket >= $1 AND bucket < $2 AND project_slug <> $3
          GROUP BY project_slug, kind, key
        ), ranked AS (
          SELECT src.*, row_number() OVER (PARTITION BY project_slug, kind ORDER BY requests DESC, key) AS rn
          FROM src
        )
        INSERT INTO #{target}
          (project_slug, bucket, kind, key, requests, bytes, s2xx, s3xx, s4xx, s5xx,
           time_ms, p50_ms, p95_ms, uniques, partial)
        SELECT r.project_slug, $1, r.kind, r.key, r.requests, r.bytes, r.s2xx, r.s3xx, r.s4xx, r.s5xx,
               r.time_ms, r.p50_ms, r.p95_ms,
               CASE WHEN r.kind = 'total' THEN
                 (SELECT count(DISTINCT v.client_hash)::integer FROM traffic_visitors v
                   WHERE v.project_slug = r.project_slug AND v.hour >= $1 AND v.hour < $2)
               END,
               $4
        FROM ranked r
        WHERE r.kind NOT IN ('route', 'referrer', 'country') OR r.rn <= $5
        """,
        [from, to, @fleet, partial, top_n]
      )

      insert_rows(target, [
        %{
          project_slug: @fleet,
          bucket: from,
          kind: "run",
          key: if(partial, do: "partial", else: "complete"),
          requests: lines,
          bytes: 0,
          s2xx: 0,
          s3xx: 0,
          s4xx: 0,
          s5xx: 0,
          time_ms: 0,
          p50_ms: nil,
          p95_ms: nil,
          uniques: children,
          partial: partial
        }
      ])
    end
    |> Repo.transaction()
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # --- partitions + retention ----------------------------------------------------

  @doc """
  Create the day partitions of `traffic_5m` from yesterday to 3 days ahead,
  and this and next month's `traffic_hourly` partition. Idempotent. Returns the
  errors (a non-empty DEFAULT partition overlapping a new range is the one
  realistic failure — logged, never raised).
  """
  @spec ensure_partitions(DateTime.t()) :: [{String.t(), term()}]
  def ensure_partitions(%DateTime{} = now) do
    today = DateTime.to_date(now)

    days = for offset <- -1..3, do: Date.add(today, offset)
    months = [Date.beginning_of_month(today), today |> Date.end_of_month() |> Date.add(1)]

    Enum.reject(
      Enum.map(days, &ensure_day_partition/1) ++ Enum.map(months, &ensure_month_partition/1),
      &(&1 == :ok)
    )
  end

  @doc "Ensure the `traffic_5m` partition holding `date` exists."
  @spec ensure_day_partition(Date.t()) :: :ok | {String.t(), term()}
  def ensure_day_partition(%Date{} = date) do
    create_partition("traffic_5m", day_partition(date), date, Date.add(date, 1))
  end

  defp ensure_month_partition(%Date{} = month) do
    first = Date.beginning_of_month(month)
    next = first |> Date.end_of_month() |> Date.add(1)
    create_partition("traffic_hourly", month_partition(first), first, next)
  end

  # Interpolated: identifiers and range bounds DDL cannot bind as parameters —
  # `parent` is a literal, `name` comes from day_partition/month_partition
  # (a fixed prefix + a formatted Date), the bounds are `Date.to_iso8601/1`.
  # sobelow_skip ["SQL.Query"]
  defp create_partition(parent, name, from, to) do
    Repo.query!(
      "CREATE TABLE IF NOT EXISTS #{name} PARTITION OF #{parent} " <>
        "FOR VALUES FROM ('#{Date.to_iso8601(from)} 00:00:00+00') TO ('#{Date.to_iso8601(to)} 00:00:00+00')"
    )

    :ok
  rescue
    e ->
      Logger.warning("Traffic.Store: could not create partition #{name}: #{Exception.message(e)}")
      {name, Exception.message(e)}
  end

  @doc false
  def day_partition(%Date{} = d), do: "traffic_5m_p" <> Calendar.strftime(d, "%Y%m%d")

  @doc false
  def month_partition(%Date{} = d), do: "traffic_hourly_p" <> Calendar.strftime(d, "%Y%m")

  @doc """
  Drop `traffic_5m` day partitions older than #{@five_min_days} days and
  `traffic_hourly` month partitions older than #{@hourly_months} months, and
  prune `traffic_visitors` past #{@visitor_hours} h. Returns the dropped names.
  """
  @spec drop_expired(DateTime.t()) :: [String.t()]
  # Interpolated: only partition names that matched ^traffic_…_p\d+$ in
  # pg_inherits (see partitions/2); the cutoff is a $n parameter.
  # sobelow_skip ["SQL.Query"]
  def drop_expired(%DateTime{} = now) do
    today = DateTime.to_date(now)
    day_cutoff = today |> Date.add(-@five_min_days) |> day_partition()

    month_cutoff =
      today
      |> Date.beginning_of_month()
      |> Date.shift(month: -@hourly_months)
      |> month_partition()

    # Names sort chronologically (zero-padded dates), so a string compare is a
    # date compare. Only names matching the pattern are ever dropped — the
    # DEFAULT partition and anything hand-made are left alone.
    dropped =
      ("traffic_5m" |> partitions(~r/^traffic_5m_p\d{8}$/) |> Enum.filter(&(&1 < day_cutoff))) ++
        ("traffic_hourly"
         |> partitions(~r/^traffic_hourly_p\d{6}$/)
         |> Enum.filter(&(&1 < month_cutoff)))

    Enum.each(dropped, &Repo.query!("DROP TABLE IF EXISTS #{&1}"))

    Repo.query!("DELETE FROM traffic_visitors WHERE hour < $1", [
      usec(DateTime.shift(now, hour: -@visitor_hours))
    ])

    dropped
  end

  @doc "Names of the partitions attached to `parent` that match `pattern`."
  @spec partitions(String.t(), Regex.t()) :: [String.t()]
  def partitions(parent, pattern) do
    %{rows: rows} =
      Repo.query!(
        "SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid " <>
          "JOIN pg_class p ON p.oid = i.inhparent WHERE p.relname = $1",
        [parent]
      )

    rows |> List.flatten() |> Enum.filter(&Regex.match?(pattern, &1)) |> Enum.sort()
  end

  @doc "Rows sitting in a DEFAULT partition (should be 0; >0 means a partition was missing)."
  @spec default_partition_rows() :: %{String.t() => non_neg_integer()}
  # Interpolated: the two literal table names in the list below.
  # sobelow_skip ["SQL.Query"]
  def default_partition_rows do
    Map.new(~w(traffic_5m traffic_hourly), fn t ->
      %{rows: [[n]]} = Repo.query!("SELECT count(*) FROM #{t}_default")
      {t, n}
    end)
  end

  # --- reads ---------------------------------------------------------------------

  @doc """
  Rows of `kinds` for one project (or every project when `slug` is nil) in
  `[from, to)` at `grain`, oldest first, as maps.
  """
  @spec series(
          :five_min | :hourly | :daily,
          String.t() | nil,
          [String.t()],
          DateTime.t(),
          DateTime.t()
        ) ::
          [map()]
  # Interpolated: `table/1` (fixed map), the fixed column list and one of two
  # literal project clauses; every value is a $n parameter.
  # sobelow_skip ["SQL.Query"]
  def series(grain, slug, kinds, %DateTime{} = from, %DateTime{} = to) do
    {project_clause, params} =
      case slug do
        nil -> {"project_slug <> $4", [usec(from), usec(to), kinds, @fleet]}
        s -> {"project_slug = $4", [usec(from), usec(to), kinds, s]}
      end

    ("SELECT #{Enum.join(@columns, ", ")} FROM #{table(grain)} " <>
       "WHERE bucket >= $1 AND bucket < $2 AND kind = ANY($3) AND #{project_clause} ORDER BY bucket")
    |> Repo.query!(params)
    |> to_maps()
  end

  @doc "The fleet `run` rows (collection completeness) in `[from, to)`."
  @spec runs(:five_min | :hourly | :daily, DateTime.t(), DateTime.t()) :: [map()]
  # Interpolated: `table/1` (fixed map) only; values are $n parameters.
  # sobelow_skip ["SQL.Query"]
  def runs(grain, %DateTime{} = from, %DateTime{} = to) do
    ("SELECT bucket, key, requests, partial FROM #{table(grain)} " <>
       "WHERE bucket >= $1 AND bucket < $2 AND project_slug = $3 AND kind = 'run' ORDER BY bucket")
    |> Repo.query!([usec(from), usec(to), @fleet])
    |> to_maps()
  end

  @doc """
  The top `limit` keys of `kind` for a project over `[from, to)`, summed, ranked
  by `order` (`:requests` or `:time_ms`).
  """
  @spec top(
          :five_min | :hourly | :daily,
          String.t(),
          String.t(),
          DateTime.t(),
          DateTime.t(),
          keyword()
        ) ::
          [map()]
  # Interpolated: `table/1` (fixed map) and `order`, which is one of two
  # literal column names; values (incl. LIMIT) are $n parameters.
  # sobelow_skip ["SQL.Query"]
  def top(grain, slug, kind, %DateTime{} = from, %DateTime{} = to, opts \\ []) do
    limit = Keyword.get(opts, :limit, 15)
    order = if Keyword.get(opts, :order, :requests) == :time_ms, do: "time_ms", else: "requests"

    """
    SELECT key, sum(requests) AS requests, sum(bytes) AS bytes, sum(s4xx) AS s4xx, sum(s5xx) AS s5xx,
           sum(time_ms) AS time_ms,
           (sum(p95_ms::bigint * requests) FILTER (WHERE p95_ms IS NOT NULL)
             / nullif(sum(requests) FILTER (WHERE p95_ms IS NOT NULL), 0))::integer AS p95_ms
    FROM #{table(grain)}
    WHERE bucket >= $1 AND bucket < $2 AND project_slug = $3 AND kind = $4
    GROUP BY key ORDER BY #{order} DESC, key LIMIT $5
    """
    |> Repo.query!([usec(from), usec(to), slug, kind, limit])
    |> to_maps()
  end

  defp to_maps(%{columns: cols, rows: rows}) do
    keys = Enum.map(cols, &String.to_existing_atom/1)
    Enum.map(rows, fn row -> keys |> Enum.zip(row) |> Map.new() |> normalize() end)
  end

  # sum()/count() come back as Decimal for bigint sums; the pages want integers.
  defp normalize(map) do
    Map.new(map, fn
      {k, %Decimal{} = d} -> {k, Decimal.to_integer(Decimal.round(d))}
      {:bucket, %DateTime{} = b} -> {:bucket, DateTime.truncate(b, :second)}
      kv -> kv
    end)
  end

  defp usec(%DateTime{} = dt), do: %{dt | microsecond: {elem(dt.microsecond, 0), 6}}

  defp to_int(%Decimal{} = d), do: d |> Decimal.round() |> Decimal.to_integer()
  defp to_int(n) when is_integer(n), do: n
  defp to_int(nil), do: 0
end

defmodule OpsCenter.AppMetrics do
  @moduledoc """
  B-3252: the private metrics apps push to OpsCenter — BEAM health from every
  app (ops_center_runtime's built-in collector) and whatever business numbers a
  project declares (users, tiers, revenue, …; see `OpsCenter.Runtime.Metrics`).

  ## Write path (`OpsCenterWeb.Api.MetricsIngestController`)

  Accepted only from a runtime capability grant (B-1452); project, server and
  placement come from the grant, never from the payload. The payload is
  validated with `OpsCenter.Runtime.Metrics.validate_payload/1` — the same function
  the pusher runs before sending — and stored with `record/4`, which REPLACES
  the series' value for that minute (a retried or duplicated push cannot
  double anything).

  ## Read path

  Business numbers: the only reader is the mission page's METRICS tab, behind
  `require_project_access/2` (platform admins + users, and the project's
  members — never another project's mission users). There is no fleet-wide
  read and no MCP tool. `latest/1` returns each series' most
  recent value per replica; `series/3` a per-bucket average across replicas
  for sparklines.

  ## Retention and daily history

  `app_metrics` is partitioned by day; `maintain/1` (called hourly from
  `Jobs.TrafficMaintenance`) creates partitions ahead and drops those older
  than 35 days. Before anything expires, the same pass folds yesterday and
  today into `app_metrics_daily` (B-3244): one closing value per project
  series per day, kept indefinitely. `trends/3` reads it for the
  user-development charts.
  """

  # B-5196: latest/series/daily feed the metrics panel; the read replica when it runs.
  alias OpsCenter.ReadRepo
  alias OpsCenter.Repo

  # --- write ---------------------------------------------------------------------
  require Logger

  @retention_days 35

  @doc """
  Store one validated payload's metrics for `{project_slug, server, placement}`
  at the minute of `received_at`. Replaces whatever that replica reported for
  the same series in the same minute.
  """
  @spec record({String.t(), String.t(), String.t()}, map(), DateTime.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def record({slug, server, placement}, %{"metrics" => metrics}, %DateTime{} = received_at) do
    bucket = minute(received_at)
    _ = ensure_day_partition(DateTime.to_date(bucket))

    rows =
      Enum.map(metrics, fn m ->
        labels = m["labels"] || %{}

        %{
          project_slug: slug,
          server: server,
          placement: placement || "",
          name: m["name"],
          labels_key: labels_key(labels),
          labels: labels,
          bucket: bucket,
          kind: m["kind"],
          unit: m["unit"],
          scope: m["scope"] || "app",
          value: m["value"] / 1
        }
      end)

    "app_metrics"
    |> Repo.insert_all(rows,
      on_conflict: {:replace, [:value, :kind, :unit, :labels, :scope]},
      conflict_target: [:project_slug, :server, :placement, :name, :labels_key, :bucket]
    )
    |> then(fn {n, _} -> {:ok, n} end)
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc "The canonical, order-independent text key of a label map."
  @spec labels_key(map()) :: String.t()

  # --- read ----------------------------------------------------------------------

  def labels_key(labels) when map_size(labels) == 0, do: ""

  def labels_key(labels) do
    labels |> Enum.sort() |> Enum.map_join(",", fn {k, v} -> "#{k}=#{v}" end)
  end

  defp minute(%DateTime{} = t), do: usec(%{DateTime.truncate(t, :second) | second: 0})

  @doc """
  The most recent value of every series a project reported in the last
  `within_s` seconds (default 1 h), one row per series per replica, sorted by
  name. Rows: `%{name, labels, labels_key, kind, unit, value, server,
  placement, bucket}`.
  """
  @spec latest(String.t(), keyword()) :: [map()]
  def latest(slug, opts \\ []) do
    since =
      DateTime.shift(
        Keyword.get(opts, :now, DateTime.utc_now()),
        second: -Keyword.get(opts, :within_s, 3_600)
      )

    """
    SELECT DISTINCT ON (name, labels_key, server, placement)
           name, labels_key, labels, kind, unit, value, server, placement, bucket
    FROM app_metrics
    WHERE project_slug = $1 AND bucket >= $2
    ORDER BY name, labels_key, server, placement, bucket DESC
    """
    |> ReadRepo.query!([slug, usec(since)])
    |> to_maps()
  end

  @doc """
  Per-`step_s` averages across replicas of one series over `[from, to)`,
  oldest first: `[%{bucket, value}]`.
  """
  # --- daily history (B-3244) -----------------------------------------------------
  @spec series(String.t(), String.t(), String.t(), DateTime.t(), DateTime.t(), pos_integer()) :: [
          map()
        ]
  def series(slug, name, labels_key, %DateTime{} = from, %DateTime{} = to, step_s \\ 300) do
    """
    SELECT to_timestamp(floor(extract(epoch FROM bucket) / $6) * $6) AS bucket, avg(value) AS value
    FROM app_metrics
    WHERE project_slug = $1 AND name = $2 AND labels_key = $3 AND bucket >= $4 AND bucket < $5
    GROUP BY 1 ORDER BY 1
    """
    |> ReadRepo.query!([slug, name, labels_key, usec(from), usec(to), step_s])
    |> to_maps()
  end

  @doc """
  Fold one UTC day of project series into `app_metrics_daily`: each replica's
  last reading of the day, combined across the replicas that reported. An
  `app`-scoped series (business gauges read from the app's own database, the
  same on every replica) is averaged, so the result is that number. A
  `replica`-scoped series (each replica's own share, such as in-memory page
  views, B-3242) is summed. Counters keep their cumulative value.

  Re-folding a day replaces its rows, so the hourly maintenance can fold
  today again and again as it fills, then close yesterday. The library's
  per-replica `beam_*` / `opscenter_*` series are not folded. Returns the row count.
  """
  @spec fold_day(Date.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def fold_day(%Date{} = day) do
    from = DateTime.new!(day, ~T[00:00:00.000000], "Etc/UTC")
    to = DateTime.new!(Date.add(day, 1), ~T[00:00:00.000000], "Etc/UTC")

    %{num_rows: n} =
      Repo.query!(
        """
        INSERT INTO app_metrics_daily
          (project_slug, name, labels_key, labels, day, kind, unit, scope, value, replicas, updated_at)
        SELECT project_slug, name, labels_key,
               (array_agg(labels ORDER BY bucket DESC))[1],
               $3::date,
               max(kind), max(unit), max(scope),
               CASE WHEN bool_or(scope = 'replica') THEN sum(value) ELSE avg(value) END,
               count(*), now()
        FROM (
          SELECT DISTINCT ON (project_slug, server, placement, name, labels_key)
                 project_slug, name, labels_key, labels, kind, unit, scope, value, bucket
          FROM app_metrics
          WHERE bucket >= $1 AND bucket < $2
            AND name NOT LIKE 'beam\\_%' AND name NOT LIKE 'opscenter\\_%'
          ORDER BY project_slug, server, placement, name, labels_key, bucket DESC
        ) last_reading
        GROUP BY project_slug, name, labels_key
        ON CONFLICT (project_slug, name, labels_key, day) DO UPDATE
          SET labels = EXCLUDED.labels, kind = EXCLUDED.kind, unit = EXCLUDED.unit, scope = EXCLUDED.scope,
              value = EXCLUDED.value, replicas = EXCLUDED.replicas, updated_at = EXCLUDED.updated_at
        """,
        [from, to, day]
      )

    {:ok, n}
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc """
  A project's daily history for `[from, to]` (inclusive dates), oldest first:
  `[%{name, labels_key, labels, kind, unit, day, value}]`. One indexed read,
  even for a year of every series.
  """
  @spec daily(String.t(), Date.t(), Date.t()) :: [map()]
  def daily(slug, %Date{} = from, %Date{} = to) do
    """
    SELECT name, labels_key, labels, kind, unit, day, value
    FROM app_metrics_daily
    WHERE project_slug = $1 AND day >= $2 AND day <= $3
    ORDER BY name, labels_key, day
    """
    |> ReadRepo.query!([slug, from, to])
    |> to_maps()
  end

  @trend_ranges %{"30d" => 30, "90d" => 90, "1y" => 365}

  @doc "The ranges the METRICS tab's trend charts offer."
  @spec trend_ranges() :: [String.t()]
  def trend_ranges, do: ~w(30d 90d 1y)

  @doc """
  The daily history of every project series over `range` (one of
  `trend_ranges/0`) ending `today`, aligned to one day axis:
  `%{range, days: [Date], series: [%{name, labels_key, labels, kind, unit,
  values: [float | nil], latest}]}`. `values` has one entry per day in
  `days`, `nil` where the series did not report, so a chart breaks its line
  instead of drawing a false zero. `latest` is the newest non-nil value.
  """
  @spec trends(String.t(), String.t(), Date.t()) :: map()
  def trends(slug, range, %Date{} = today \\ Date.utc_today()) do
    range = if Map.has_key?(@trend_ranges, range), do: range, else: "30d"
    from = Date.add(today, 1 - Map.fetch!(@trend_ranges, range))
    days = Enum.to_list(Date.range(from, today))

    # --- partitions + retention ------------------------------------------------------
    series =
      slug
      |> daily(from, today)
      |> Enum.chunk_by(&{&1.name, &1.labels_key})
      |> Enum.map(fn [first | _] = rows ->
        by_day = Map.new(rows, &{&1.day, &1.value})
        last = List.last(rows)

        %{
          name: first.name,
          labels_key: first.labels_key,
          labels: last.labels,
          kind: last.kind,
          unit: last.unit,
          values: Enum.map(days, &Map.get(by_day, &1)),
          latest: last.value
        }
      end)

    %{range: range, days: days, series: series}
  end

  defp to_maps(%{columns: cols, rows: rows}) do
    keys = Enum.map(cols, &String.to_existing_atom/1)
    Enum.map(rows, fn row -> keys |> Enum.zip(row) |> Map.new() end)
  end

  @doc """
  Create day partitions yesterday..+3, fold yesterday and today into the daily
  history (B-3244), drop partitions past retention. Returns dropped names.
  """
  @spec maintain(DateTime.t()) :: [String.t()]
  def maintain(%DateTime{} = now) do
    today = DateTime.to_date(now)
    for offset <- -1..3, do: ensure_day_partition(Date.add(today, offset))

    for day <- [Date.add(today, -1), today] do
      with {:error, reason} <- fold_day(day),
           do: Logger.warning("AppMetrics: daily fold of #{day} failed: #{reason}")
    end

    cutoff = today |> Date.add(-@retention_days) |> partition_name()

    %{rows: rows} =
      Repo.query!(
        "SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid " <>
          "JOIN pg_class p ON p.oid = i.inhparent WHERE p.relname = 'app_metrics'"
      )

    dropped =
      rows
      |> List.flatten()
      |> Enum.filter(&(Regex.match?(~r/^app_metrics_p\d{8}$/, &1) and &1 < cutoff))

    Enum.each(dropped, &drop_partition/1)
    dropped
  end

  @doc false
  def partition_name(%Date{} = d), do: "app_metrics_p" <> Calendar.strftime(d, "%Y%m%d")

  # Interpolated: identifiers and range bounds DDL cannot bind — `name` is a
  # fixed prefix + a formatted Date, the bounds are Date.to_iso8601/1.
  # sobelow_skip ["SQL.Query"]
  defp ensure_day_partition(%Date{} = date) do
    Repo.query!(
      "CREATE TABLE IF NOT EXISTS #{partition_name(date)} PARTITION OF app_metrics " <>
        "FOR VALUES FROM ('#{Date.to_iso8601(date)} 00:00:00+00') TO ('#{Date.to_iso8601(Date.add(date, 1))} 00:00:00+00')"
    )

    :ok
  rescue
    e ->
      Logger.warning("AppMetrics: could not create partition for #{date}: #{Exception.message(e)}")

      {:error, Exception.message(e)}
  end

  # Interpolated: only names that matched ^app_metrics_p\d{8}$ in pg_inherits.
  # sobelow_skip ["SQL.Query"]
  defp drop_partition(name), do: Repo.query!("DROP TABLE IF EXISTS #{name}")

  defp usec(%DateTime{} = dt), do: %{dt | microsecond: {elem(dt.microsecond, 0), 6}}
end

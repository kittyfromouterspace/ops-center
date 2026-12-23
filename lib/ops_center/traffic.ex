defmodule OpsCenter.Traffic do
  @moduledoc """
  Traffic analytics, phase 1 (family `traffic-analytics`, B-3235..B-3241):
  per-project request traffic measured at the edge, from the HAProxy access
  log that already lands in VictoriaLogs.

  Pipeline, every 5 minutes (`Jobs.TrafficRollup`):

      Collector (per-HAProxy-host VictoriaLogs read, completeness)
        → LogLine (parse, incl. the B-3235 header captures)
        → Classifier (human | bot | live | excluded; routes; referrers)
        → Aggregate (rows + hashed visitor ids)
        → Store (replace the 5-minute bucket)

  and hourly (`Jobs.TrafficMaintenance`): fold 5-minute → hourly → daily,
  create partitions ahead, drop expired ones, prune visitor ids.

  What the edge CAN'T see, and the pages say so: LiveView navigation after
  the first load happens over one websocket, so these are requests, not page
  views (phase 2, B-3242, counts page views in-app). Bots, visitors, sources and
  countries are only measured from the capture rollout (B-3235) on.
  """

  alias OpsCenter.Domain.Project
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenter.Traffic.Aggregate
  alias OpsCenter.Traffic.Collector
  alias OpsCenter.Traffic.Store

  require Logger

  @bucket_s 300

  # --- the 5-minute rollup ---------------------------------------------------

  @doc "The start of the 5-minute bucket containing `t`."
  @spec bucket_start(DateTime.t()) :: DateTime.t()
  def bucket_start(%DateTime{} = t) do
    unix = DateTime.to_unix(t)
    DateTime.from_unix!(unix - rem(unix, @bucket_s))
  end

  @doc """
  The buckets one rollup pass (re)writes at `now`: the last two CLOSED ones.
  The older one is collected a second time to pick up log lines that arrived
  late; a bucket is replaced, so that never double counts.
  """
  @spec due_buckets(DateTime.t()) :: [DateTime.t()]
  def due_buckets(%DateTime{} = now) do
    current = bucket_start(now)
    [DateTime.shift(current, second: -2 * @bucket_s), DateTime.shift(current, second: -@bucket_s)]
  end

  @doc """
  Collect, aggregate and store one 5-minute bucket. Returns a summary map.
  Options are passed to `Collector.collect/3` (tests inject `:query_fun`).
  """
  @spec rollup_bucket(DateTime.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def rollup_bucket(%DateTime{} = bucket, opts \\ []) do
    to = DateTime.shift(bucket, second: @bucket_s)
    _ = Store.ensure_day_partition(DateTime.to_date(bucket))

    collected = Collector.collect(bucket, to, opts)

    {rows, visitors} =
      Aggregate.build(collected.lines, bucket,
        partial: collected.partial,
        own_hosts: own_hosts(),
        salt: salt(DateTime.to_date(bucket))
      )

    case Store.replace_bucket(bucket, rows, visitors) do
      :ok ->
        {:ok,
         %{
           bucket: bucket,
           lines: length(collected.lines),
           unparsed: collected.unparsed,
           rows: length(rows),
           visitors: length(visitors),
           partial: collected.partial,
           errors: collected.errors,
           truncated: collected.truncated
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Tell Mission Control and the traffic tabs that a bucket was rewritten."
  def broadcast_updated(bucket), do: Broadcaster.broadcast(:traffic, %{bucket: bucket})

  # --- maintenance -----------------------------------------------------------

  @doc """
  Hourly upkeep: partitions ahead, fold the last two closed hours, fold today
  and yesterday into daily rows, drop expired partitions and visitor ids.
  Every step is idempotent and independent; a failure is reported, not raised.
  """
  @spec run_maintenance(DateTime.t()) :: map()
  def run_maintenance(%DateTime{} = now \\ DateTime.utc_now()) do
    partition_errors = Store.ensure_partitions(now)
    hour = %{now | minute: 0, second: 0, microsecond: {0, 0}}
    day = DateTime.new!(DateTime.to_date(now), ~T[00:00:00], "Etc/UTC")

    hours = for h <- [-2, -1], do: DateTime.shift(hour, hour: h)
    days = [DateTime.shift(day, day: -1), day]

    fold_results =
      Enum.map(hours, &{:hour, &1, Store.fold_hour(&1, now)}) ++
        Enum.map(days, &{:day, &1, Store.fold_day(&1, now)})

    dropped = Store.drop_expired(now)

    %{
      partition_errors: partition_errors,
      folds: fold_results,
      dropped: dropped,
      default_rows: Store.default_partition_rows()
    }
  end

  # --- reads for the pages -----------------------------------------------------

  @ranges %{
    "24h" => {86_400, :five_min},
    "7d" => {7 * 86_400, :hourly},
    "30d" => {30 * 86_400, :hourly},
    "90d" => {90 * 86_400, :daily},
    "1y" => {365 * 86_400, :daily}
  }

  @doc "The range keys a page may ask for, shortest first."
  def ranges, do: ~w(24h 7d 30d 90d 1y)

  @doc """
  B-3240: the Mission Control strip — human requests per 5 minutes over the
  last 24 h for every project, plus per-project headline numbers.
  """
  @spec fleet_overview(DateTime.t()) :: map()
  def fleet_overview(%DateTime{} = now \\ DateTime.utc_now()) do
    to = bucket_start(now)
    from = DateTime.shift(to, day: -1)
    hour_ago = DateTime.shift(to, hour: -1)
    day_ago_from = DateTime.shift(hour_ago, day: -1)
    day_ago_to = DateTime.shift(to, day: -1)

    rows =
      Store.series(:five_min, nil, ["class", "total"], DateTime.shift(from, hour: -1), to, now: now)

    human = Enum.filter(rows, &(&1.kind == "class" and &1.key == "human"))
    totals = Enum.filter(rows, &(&1.kind == "total"))
    buckets = bucket_list(from, to, @bucket_s)

    projects =
      human
      |> Enum.group_by(& &1.project_slug)
      |> Enum.map(fn {slug, ps} ->
        by_bucket = Map.new(ps, &{&1.bucket, &1.requests})
        slug_totals = Enum.filter(totals, &(&1.project_slug == slug))

        last_hour = sum_in(ps, hour_ago, to, :requests)
        same_hour_yesterday = sum_in(ps, day_ago_from, day_ago_to, :requests)
        hour_total = sum_in(slug_totals, hour_ago, to, :requests)
        hour_5xx = sum_in(slug_totals, hour_ago, to, :s5xx)

        %{
          slug: slug,
          series: Enum.map(buckets, &Map.get(by_bucket, &1, 0)),
          last_hour: last_hour,
          same_hour_yesterday: same_hour_yesterday,
          error_share: if(hour_total > 0, do: hour_5xx / hour_total, else: 0.0),
          day_total: Enum.sum(Map.values(by_bucket))
        }
      end)
      |> Enum.reject(&(&1.day_total == 0 and &1.last_hour == 0))
      |> Enum.sort_by(&{-&1.day_total, &1.slug})

    runs = Store.runs(:five_min, from, to, now: now)

    %{
      buckets: buckets,
      projects: projects,
      partial: for(r <- runs, r.partial, do: r.bucket),
      collected: length(runs),
      expected: length(buckets),
      from: from,
      to: to
    }
  rescue
    e ->
      Logger.warning("Traffic.fleet_overview failed: #{Exception.message(e)}")
      %{buckets: [], projects: [], partial: [], collected: 0, expected: 0, from: now, to: now}
  end

  @doc """
  B-3241: one project's traffic report over `range` (see `ranges/0`):
  a series of totals + class split, and the top routes, referrers and
  countries. Routes are ranked by time spent for an internal project and by
  requests for a public one.
  """
  @spec project_report(map(), String.t(), DateTime.t()) :: map()
  def project_report(project, range, %DateTime{} = now \\ DateTime.utc_now()) do
    {seconds, grain} = Map.get(@ranges, range, @ranges["24h"])
    range = if Map.has_key?(@ranges, range), do: range, else: "24h"
    step = step_seconds(grain)
    to = now |> align(step) |> DateTime.shift(second: if(grain == :five_min, do: 0, else: step))
    from = DateTime.shift(to, second: -seconds)
    slug = project.slug
    audience = Map.get(project, :audience) || :public

    rows = Store.series(grain, slug, ["total", "class"], from, to, now: now)
    totals = Enum.filter(rows, &(&1.kind == "total"))
    classes = rows |> Enum.filter(&(&1.kind == "class")) |> Enum.group_by(& &1.key)
    buckets = bucket_list(from, to, step)
    total_by = Map.new(totals, &{&1.bucket, &1})

    series =
      Enum.map(buckets, fn b ->
        t = Map.get(total_by, b)

        %{
          bucket: b,
          human: class_at(classes, "human", b),
          bot: class_at(classes, "bot", b),
          live: class_at(classes, "live", b),
          s5xx: (t && t.s5xx) || 0,
          p95_ms: t && t.p95_ms,
          uniques: t && t.uniques
        }
      end)

    route_order = if audience == :internal, do: :time_ms, else: :requests

    summary = summarize(totals, classes)

    %{
      range: range,
      grain: grain,
      audience: audience,
      from: from,
      to: to,
      series: series,
      summary: summary,
      routes: Store.top(grain, slug, "route", from, to, order: route_order, limit: 15, now: now),
      referrers: Store.top(grain, slug, "referrer", from, to, limit: 10, now: now),
      countries: Store.top(grain, slug, "country", from, to, limit: 12, now: now),
      slots: Store.top(grain, slug, "slot", from, to, limit: 6, now: now),
      partial: for(r <- Store.runs(grain, from, to, now: now), r.partial, do: r.bucket)
    }
  end

  defp summarize(totals, classes) do
    requests = Enum.sum_by(totals, & &1.requests)
    weighted = totals |> Enum.filter(& &1.p95_ms) |> Enum.map(&{&1.p95_ms, &1.requests})
    weight = Enum.sum_by(weighted, &elem(&1, 1))

    %{
      requests: requests,
      human: classes |> Map.get("human", []) |> Enum.sum_by(& &1.requests),
      bot: classes |> Map.get("bot", []) |> Enum.sum_by(& &1.requests),
      live: classes |> Map.get("live", []) |> Enum.sum_by(& &1.requests),
      excluded: classes |> Map.get("excluded", []) |> Enum.sum_by(& &1.requests),
      s4xx: Enum.sum_by(totals, & &1.s4xx),
      s5xx: Enum.sum_by(totals, & &1.s5xx),
      bytes: Enum.sum_by(totals, & &1.bytes),
      time_ms: Enum.sum_by(totals, & &1.time_ms),
      p95_ms: if(weight > 0, do: div(Enum.sum_by(weighted, fn {p, w} -> p * w end), weight)),
      # Visitors are unique per bucket (5 min / hour / day), so a sum would
      # count a returning visitor once per bucket. The page shows the peak
      # bucket and the per-bucket series instead of pretending to a range total.
      peak_uniques: totals |> Enum.map(&(&1.uniques || 0)) |> Enum.max(fn -> 0 end)
    }
  end

  defp class_at(classes, key, bucket) do
    classes
    |> Map.get(key, [])
    |> Enum.find_value(0, &(&1.bucket == bucket && &1.requests))
  end

  defp step_seconds(:five_min), do: @bucket_s
  defp step_seconds(:hourly), do: 3_600
  defp step_seconds(:daily), do: 86_400

  defp align(%DateTime{} = t, step) do
    unix = DateTime.to_unix(t)
    DateTime.from_unix!(unix - rem(unix, step))
  end

  defp bucket_list(from, to, step) do
    count = div(DateTime.diff(to, from), step)

    if count <= 0,
      do: [],
      else: for(i <- 0..(count - 1), do: DateTime.shift(from, second: i * step))
  end

  defp sum_in(rows, from, to, field) do
    rows
    |> Enum.filter(&(DateTime.compare(&1.bucket, from) != :lt and DateTime.before?(&1.bucket, to)))
    |> Enum.sum_by(&Map.get(&1, field, 0))
  end

  # --- inputs ------------------------------------------------------------------

  defp own_hosts do
    case Ash.read(Project, authorize?: false) do
      {:ok, projects} ->
        Map.new(projects, fn p ->
          {p.slug, Enum.reject([p.domain | p.domains || []], &(&1 in [nil, ""]))}
        end)

      _ ->
        %{}
    end
  end

  # The visitor salt needs a secret only this deployment holds; without one,
  # visitors are simply not counted (never hashed under a guessable key).
  defp salt(date) do
    case Application.get_env(:ops_center, OpsCenterWeb.Endpoint, [])[:secret_key_base] do
      secret when is_binary(secret) and byte_size(secret) >= 32 ->
        Aggregate.daily_salt(secret, date)

      _ ->
        nil
    end
  end
end

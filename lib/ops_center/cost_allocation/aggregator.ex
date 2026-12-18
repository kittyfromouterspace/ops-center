defmodule OpsCenter.CostAllocation.Aggregator do
  @moduledoc """
  B-671 (epic B-668): reduce `replica_usage_samples` (B-670) into per-project /
  per-mission-group usage for a billing window. No cost model; that is
  `OpsCenter.CostAllocation.CostModel`'s job.

  ## Closed months are stored (2026-11-07)

  Raw samples are kept for 40 days (`Jobs.ReplicaUsageSamplePruner`), so a past
  month cannot always be re-aggregated. `usage_for_period/2` is what callers
  use: a CLOSED month with stored `ProjectUsageMonth` rows reads them; the
  in-progress month, or a closed one not yet stored, is computed live from raw.
  `close_month/2` stores a closed month (the rollup and the pruner call it).

  Raw SQL over Ash reads here for the same reason `FleetStatus` does it: the
  natural shape is a small read-only join across resources owned by different
  writers, with counter-delta math (`MAX - MIN`) Ash aggregates don't express
  cleanly.

  ## What "usage" means (manifest §3.3, B-117)

    * CPU / IO / oom are **cumulative** counters → per-replica delta `MAX - MIN`
      over the window, `GREATEST(…, 0)` to swallow a within-window cgroup reset.
    * Memory is **instantaneous** → `AVG` (mean footprint) / `MAX` (peak).

  A project's RAM **footprint** is the Σ over its replicas of each replica's mean
  memory — a 6-VM project footprints more than a 1-VM project of the same per-VM
  size, which is exactly what the epic weights recharge by. `mean_mem_used_mb` at
  the outer level is the SUM (footprint), not an average across replicas.

  ## B-673 defensive contract

  Every "which projects are running" fact here comes from `replica_states`
  (heartbeat truth) — a project with samples in the window is by construction one
  that was running. We never read `projects.status` (known stale — coding_agent /
  other_app report `stopped` while heartbeating).
  """

  alias OpsCenter.CostAllocation.ProjectUsageMonth
  alias OpsCenter.Repo

  @usage_fields [
    :slug,
    :mission_group,
    :cpu_seconds,
    :mem_footprint_mb,
    :mean_mem_anon_mb,
    :peak_mem_mb,
    :read_bytes,
    :write_bytes,
    :sample_count
  ]

  @doc """
  Per-project usage for a period (see the moduledoc): stored rows for a closed,
  stored month, otherwise live from raw. Same shape as `usage_by_project/2`.
  """
  @spec usage_for_period(map(), DateTime.t()) :: [map()]
  def usage_for_period(period, now \\ DateTime.utc_now()) do
    case closed?(period, now) && stored(period) do
      [_ | _] = rows -> rows
      _ -> usage_by_project(period.start_dt, period.end_dt)
    end
  end

  @doc """
  Make sure a CLOSED month is stored and return its usage. Already stored →
  the stored rows, untouched (raw may be gone by now, and a re-aggregation over
  a pruned window would under-count). Not stored → aggregated from raw and
  upserted. An open month is computed and NOT stored.
  """
  @spec close_month(map(), DateTime.t()) :: [map()]
  def close_month(period, now \\ DateTime.utc_now()) do
    case stored(period) do
      [_ | _] = rows ->
        rows

      [] ->
        rows = usage_by_project(period.start_dt, period.end_dt)

        if closed?(period, now) do
          Enum.each(
            rows,
            &ProjectUsageMonth.upsert!(Map.put(&1, :period_start, period.start_date),
              authorize?: false
            )
          )
        end

        rows
    end
  end

  @doc "Whether `period` has stored per-project rows."
  @spec stored?(map()) :: boolean()
  def stored?(period), do: stored(period) != []

  defp stored(period) do
    case ProjectUsageMonth.for_period(period.start_date, authorize?: false) do
      {:ok, rows} -> Enum.map(rows, &Map.take(&1, @usage_fields))
      _ -> []
    end
  end

  defp closed?(period, now), do: DateTime.compare(period.end_dt, now) != :gt

  @doc """
  Per-project usage over `[period_start, period_end)` (both `DateTime`).

  Returns a list of maps sorted by CPU desc:

      %{slug:, mission_group:, cpu_seconds:, mem_footprint_mb:, mean_mem_anon_mb:,
        peak_mem_mb:, read_bytes:, write_bytes:, sample_count:}

  `mission_group` is `COALESCE(projects.mission_group, projects.slug)` — an
  ungrouped project defaults to its own slug (no migration needed, per the epic).
  """
  # The SQL is a literal heredoc with $n parameters; nothing is interpolated.
  # sobelow_skip ["SQL.Query"]
  def usage_by_project(%DateTime{} = period_start, %DateTime{} = period_end) do
    sql = """
    WITH deltas AS (
      SELECT project_id, server_id, placement_name,
        GREATEST(MAX(cgroup_cpu_usage_usec) - MIN(cgroup_cpu_usage_usec), 0) / 1000000.0 AS cpu_s,
        GREATEST(MAX(cgroup_io_read_bytes)  - MIN(cgroup_io_read_bytes),  0)             AS read_b,
        GREATEST(MAX(cgroup_io_write_bytes) - MIN(cgroup_io_write_bytes), 0)             AS write_b,
        AVG(cgroup_mem_used_mb) AS mean_mem_mb,
        AVG(cgroup_mem_anon_mb) AS mean_anon_mb,
        MAX(cgroup_mem_peak_mb) AS peak_mem_mb,
        COUNT(*)                AS n
      FROM replica_usage_samples
      WHERE sampled_at >= $1 AND sampled_at < $2 AND cgroup_cpu_usage_usec IS NOT NULL
      GROUP BY project_id, server_id, placement_name
    )
    SELECT p.slug,
           COALESCE(p.mission_group, p.slug) AS mission_group,
           COALESCE(SUM(d.cpu_s), 0)                        AS cpu_seconds,
           COALESCE(SUM(d.mean_mem_mb), 0)                  AS mem_footprint_mb,
           COALESCE(SUM(d.mean_anon_mb), 0)                 AS mem_anon_footprint_mb,
           COALESCE(MAX(d.peak_mem_mb), 0)                  AS peak_mem_mb,
           COALESCE(SUM(d.read_b), 0)::bigint               AS read_bytes,
           COALESCE(SUM(d.write_b), 0)::bigint              AS write_bytes,
           COALESCE(SUM(d.n), 0)::bigint                    AS sample_count
    FROM deltas d
    JOIN projects p ON p.id = d.project_id
    GROUP BY p.slug, COALESCE(p.mission_group, p.slug)
    ORDER BY cpu_seconds DESC NULLS LAST
    """

    %{rows: rows} = Repo.query!(sql, [period_start, period_end])

    Enum.map(rows, fn [
                        slug,
                        mission_group,
                        cpu_s,
                        mem_footprint,
                        anon_footprint,
                        peak,
                        read_b,
                        write_b,
                        n
                      ] ->
      %{
        slug: slug,
        mission_group: mission_group,
        cpu_seconds: to_f(cpu_s),
        mem_footprint_mb: to_f(mem_footprint),
        mean_mem_anon_mb: to_f(anon_footprint),
        peak_mem_mb: to_f(peak),
        read_bytes: read_b || 0,
        write_bytes: write_b || 0,
        sample_count: n || 0
      }
    end)
  end

  @doc """
  Declared-RAM fallback footprint per mission_group (MB), from the CURRENT
  `replica_states` snapshot — used as the split weight when the period has too few
  usage samples to trust (the cold-start month). Per live replica the declared RAM
  is `COALESCE(cgroup_mem_limit_mb, projects.memory_mb)`; summed per group.

  "Live" = a replica heartbeated within `fresh_seconds` and is not `:down` — again
  heartbeat truth, never `projects.status` (B-673). Returns `%{mission_group => mb}`.
  """
  # The SQL is a literal heredoc with $n parameters; nothing is interpolated.
  # sobelow_skip ["SQL.Query"]
  def declared_ram_by_group(fresh_seconds \\ 600) do
    sql = """
    SELECT COALESCE(p.mission_group, p.slug) AS mission_group,
           SUM(COALESCE(rs.cgroup_mem_limit_mb, p.memory_mb))::float AS declared_mb
    FROM replica_states rs
    JOIN projects p ON p.id = rs.project_id
    WHERE rs.last_heartbeat_at >= (now() AT TIME ZONE 'utc') - make_interval(secs => $1)
      AND rs.health <> 'down'
    GROUP BY COALESCE(p.mission_group, p.slug)
    """

    %{rows: rows} = Repo.query!(sql, [fresh_seconds])

    Map.new(rows, fn [group, mb] -> {group, to_f(mb)} end)
  end

  defp to_f(nil), do: 0.0
  defp to_f(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_f(n) when is_integer(n), do: n * 1.0
  defp to_f(n) when is_float(n), do: n
end

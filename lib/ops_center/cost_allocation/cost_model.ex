defmodule OpsCenter.CostAllocation.CostModel do
  @moduledoc """
  B-671 (epic B-668) v1 cost model — a pure function from usage + pool sizes to a
  per-mission-group recharge. No IO; deterministic; unit-tested.

  ## The split

  1. Roll the per-project usage rows (from `Aggregator.usage_by_project/2`) up to
     mission_group aggregates.
  2. Pick each group's **weight** = its RAM footprint:
       * `:usage` — the summed mean cgroup memory from samples, **iff** the group
         has ≥ `min_samples_for_usage_weight` samples in the window;
       * `:declared` — otherwise, the group's current declared RAM
         (`Aggregator.declared_ram_by_group/1`). This is the cold-start fallback
         for the first month(s) while B-670 is still accruing history, and is what
         the epic's baseline table uses.
     Per-group basis (not fleet-wide) so a brand-new box with no samples still
     bills off declared RAM while established groups bill off real usage.
  3. `share = weight / Σ weights`; `compute_cost = share × compute_pool`.
  4. Meilisearch carve-out: `meili_pool` is added 100% to `meili_group` (example_app).
  5. Absorption: an `absorbed_groups` member's `monthly_cost_cents` is 0 (the operator
     pays); its computed share is still recorded in `source_snapshot_json`.

  The recharge total across NON-absorbed groups + the absorbed share = the pools,
  within rounding (AC: reconciles to the bank CSV).
  """

  @doc "The configured model inputs, with the compiled defaults from config.exs."
  def config do
    Application.get_env(:ops_center, :cost_allocation, [])
  end

  @doc """
  Compute per-mission-group allocation records for `[period_start, period_end)`
  (both `Date`). `usage_rows` is `Aggregator.usage_by_project/2` output;
  `declared_ram` is `Aggregator.declared_ram_by_group/1` output. Returns a list of
  maps directly upsertable into `OpsCenter.CostAllocation.CostAllocation`.
  """
  def allocate(usage_rows, declared_ram, %Date{} = period_start, %Date{} = period_end, opts \\ config()) do
    compute_pool = num(opts[:compute_pool], 0)
    meili_pool = num(opts[:meili_pool], 0)
    meili_group = opts[:meili_group]
    absorbed = MapSet.new(opts[:absorbed_groups] || [])
    currency = opts[:currency] || "EUR"
    min_samples = opts[:min_samples_for_usage_weight] || 100

    groups = roll_up(usage_rows)

    # Universe of groups = those with usage + those with only declared RAM (e.g.
    # a group whose VMs carry no cgroup data yet, or an absorbed group).
    all_group_names =
      MapSet.union(MapSet.new(Map.keys(groups)), MapSet.new(Map.keys(declared_ram)))

    weighted =
      Enum.map(all_group_names, fn name ->
        g = Map.get(groups, name, empty_group(name))
        {weight, basis} = weight_for(g, declared_ram, min_samples)
        {name, g, weight, basis}
      end)

    total_weight = weighted |> Enum.map(fn {_, _, w, _} -> w end) |> Enum.sum()

    weighted
    |> Enum.map(fn {name, g, weight, basis} ->
      share = if total_weight > 0, do: weight / total_weight, else: 0.0
      compute_cost = share * compute_pool
      meili_add = if name == meili_group, do: meili_pool, else: 0.0
      raw_cost = compute_cost + meili_add
      absorbed? = MapSet.member?(absorbed, name)
      recharge_cents = if absorbed?, do: 0, else: round(raw_cost * 100)

      %{
        mission_group: name,
        period_start: period_start,
        period_end: period_end,
        cpu_seconds: g.cpu_seconds,
        mem_footprint_mb: g.mem_footprint_mb,
        mean_mem_anon_mb: g.mean_mem_anon_mb,
        peak_mem_mb: g.peak_mem_mb,
        read_bytes: g.read_bytes,
        write_bytes: g.write_bytes,
        monthly_cost_cents: recharge_cents,
        currency: currency,
        source_snapshot_json: %{
          "weight_basis" => Atom.to_string(basis),
          "weight_mb" => weight,
          "share" => share,
          "compute_pool" => compute_pool,
          "meili_pool_added" => meili_add,
          "raw_cost" => raw_cost,
          "absorbed" => absorbed?,
          "currency" => currency,
          "sample_count" => g.sample_count,
          "members" => g.members
        }
      }
    end)
    |> Enum.sort_by(& &1.monthly_cost_cents, :desc)
  end

  # --- rollup ---------------------------------------------------------------

  defp roll_up(usage_rows) do
    usage_rows
    |> Enum.group_by(& &1.mission_group)
    |> Map.new(fn {name, rows} ->
      {name,
       %{
         mission_group: name,
         cpu_seconds: sum_by(rows, :cpu_seconds),
         mem_footprint_mb: sum_by(rows, :mem_footprint_mb),
         mean_mem_anon_mb: sum_by(rows, :mean_mem_anon_mb),
         peak_mem_mb: rows |> Enum.map(& &1.peak_mem_mb) |> max_or_zero(),
         read_bytes: sum_by(rows, :read_bytes),
         write_bytes: sum_by(rows, :write_bytes),
         sample_count: sum_by(rows, :sample_count),
         members:
           Enum.map(rows, fn r ->
             %{
               "slug" => r.slug,
               "cpu_seconds" => r.cpu_seconds,
               "mem_footprint_mb" => r.mem_footprint_mb,
               "sample_count" => r.sample_count
             }
           end)
       }}
    end)
  end

  defp empty_group(name) do
    %{
      mission_group: name,
      cpu_seconds: 0.0,
      mem_footprint_mb: 0.0,
      mean_mem_anon_mb: 0.0,
      peak_mem_mb: 0.0,
      read_bytes: 0,
      write_bytes: 0,
      sample_count: 0,
      members: []
    }
  end

  # Usage footprint if the group is well-sampled, else the declared-RAM fallback.
  defp weight_for(g, declared_ram, min_samples) do
    if g.sample_count >= min_samples and g.mem_footprint_mb > 0 do
      {g.mem_footprint_mb, :usage}
    else
      {Map.get(declared_ram, g.mission_group, 0.0), :declared}
    end
  end

  defp sum_by(rows, key), do: rows |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()
  defp max_or_zero([]), do: 0.0
  defp max_or_zero(list), do: Enum.max(list)

  defp num(nil, default), do: default
  defp num(n, _default) when is_number(n), do: n
end

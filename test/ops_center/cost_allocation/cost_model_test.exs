defmodule OpsCenter.CostAllocation.CostModelTest do
  use ExUnit.Case, async: true

  alias OpsCenter.CostAllocation.CostModel

  @period_start ~D[2026-07-01]
  @period_end ~D[2026-08-01]

  # The epic B-668 declared-RAM baseline (GB → MB), the cold-start weight basis.
  @declared %{
    "example_app" => 104 * 1024.0,
    "ops_center" => 33 * 1024.0,
    "other_app" => 8 * 1024.0,
    "blog" => 2 * 1024.0,
    "third_app" => 2 * 1024.0,
    "chat-vm" => 2 * 1024.0
  }

  @opts [
    currency: "EUR",
    compute_pool: 260,
    meili_pool: 0,
    meili_group: "example_app",
    absorbed_groups: ["ops_center", "blog", "third_app", "chat-vm"],
    # Force the declared-RAM fallback (no usage samples in this pure test).
    min_samples_for_usage_weight: 100
  ]

  defp allocate(usage \\ [], declared \\ @declared) do
    usage
    |> CostModel.allocate(declared, @period_start, @period_end, @opts)
    |> Map.new(&{&1.mission_group, &1})
  end

  test "reconciles to the epic baseline: example_app ~179, other_app ~14 EUR" do
    by_group = allocate()

    # 104/151 * 260 = 179.07 EUR
    assert_in_delta by_group["example_app"].monthly_cost_cents, 17_907, 5
    # 8/151 * 260 = 13.77 EUR
    assert_in_delta by_group["other_app"].monthly_cost_cents, 1_377, 5
  end

  test "absorbed groups (control plane + incubating) are charged 0" do
    by_group = allocate()

    for g <- ["ops_center", "blog", "third_app", "chat-vm"] do
      assert by_group[g].monthly_cost_cents == 0
      # …but their computed share is recorded for transparency.
      assert by_group[g].source_snapshot_json["absorbed"] == true
      assert by_group[g].source_snapshot_json["raw_cost"] > 0
    end
  end

  test "the full pool is conserved: Σ raw computed cost == compute_pool" do
    total_raw =
      allocate()
      |> Map.values()
      |> Enum.map(& &1.source_snapshot_json["raw_cost"])
      |> Enum.sum()

    assert_in_delta total_raw, 260.0, 0.001
  end

  test "recharge (non-absorbed only) is the two graduated entities' share" do
    recharge_cents =
      allocate() |> Map.values() |> Enum.map(& &1.monthly_cost_cents) |> Enum.sum()

    # example_app + other_app ≈ 179.07 + 13.77 = 192.84 EUR
    assert_in_delta recharge_cents, 19_284, 10
  end

  test "Meilisearch carve-out adds 100% of the meili pool to example_app" do
    opts = Keyword.put(@opts, :meili_pool, 40)

    by_group =
      []
      |> CostModel.allocate(@declared, @period_start, @period_end, opts)
      |> Map.new(&{&1.mission_group, &1})

    # example_app now = 179.07 (compute share) + 40 (meili) = 219.07 EUR
    assert_in_delta by_group["example_app"].monthly_cost_cents, 21_907, 5
    assert by_group["example_app"].source_snapshot_json["meili_pool_added"] == 40
  end

  test "usage weight is preferred once a group is well-sampled" do
    # example_app has real samples; give it a footprint that dominates. Other groups
    # fall back to declared RAM.
    usage = [
      %{
        slug: "example_app",
        mission_group: "example_app",
        cpu_seconds: 5000.0,
        mem_footprint_mb: 200_000.0,
        mean_mem_anon_mb: 100_000.0,
        peak_mem_mb: 40_000.0,
        read_bytes: 10,
        write_bytes: 20,
        sample_count: 5000
      }
    ]

    by_group = allocate(usage)
    assert by_group["example_app"].source_snapshot_json["weight_basis"] == "usage"
    assert by_group["example_app"].source_snapshot_json["weight_mb"] == 200_000.0
    assert by_group["example_app"].cpu_seconds == 5000.0
    # other_app still on declared RAM.
    assert by_group["other_app"].source_snapshot_json["weight_basis"] == "declared"
  end

  test "no data anywhere yields zero-cost rows, not a crash" do
    assert CostModel.allocate([], %{}, @period_start, @period_end, @opts) == []
  end
end

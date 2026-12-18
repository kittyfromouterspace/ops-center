defmodule OpsCenter.CostAllocation.RollupIntegrationTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.CostAllocation.Aggregator
  alias OpsCenter.CostAllocation.CostAllocation
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.ReplicaUsageSample
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.CostAllocationRollup

  require Ash.Query

  @jul_start ~U[2026-07-01 00:00:00.000000Z]
  @jul_end ~U[2026-08-01 00:00:00.000000Z]

  defp sample!(project, server, at, cpu_usec, mem_mb) do
    ReplicaUsageSample.create(
      %{
        project_id: project.id,
        server_id: server.id,
        placement_name: "default",
        sampled_at: at,
        cgroup_cpu_usage_usec: cpu_usec,
        cgroup_mem_used_mb: mem_mb,
        cgroup_mem_anon_mb: mem_mb,
        cgroup_mem_peak_mb: mem_mb + 100
      },
      authorize?: false
    )
  end

  defp uniq(p), do: "#{p}-#{System.unique_integer([:positive])}"

  test "aggregator computes the CPU-seconds delta and RAM footprint per project" do
    project = Factory.create!(:project, %{slug: uniq("ca"), mission_group: uniq("grp")})
    server = Factory.create!(:server, %{name: uniq("ca-srv")})

    sample!(project, server, ~U[2026-07-02 00:00:00.000000Z], 1_000_000, 500)
    sample!(project, server, ~U[2026-07-30 00:00:00.000000Z], 61_000_000, 500)

    [row] = Aggregator.usage_by_project(@jul_start, @jul_end)

    assert row.slug == project.slug
    # (61e6 - 1e6) usec / 1e6 = 60 CPU-seconds
    assert_in_delta row.cpu_seconds, 60.0, 0.001
    # single replica, mean mem 500 → footprint 500
    assert_in_delta row.mem_footprint_mb, 500.0, 0.001
    assert row.sample_count == 2
  end

  test "a within-window counter reset does not produce a negative delta" do
    project = Factory.create!(:project, %{slug: uniq("ca-reset"), mission_group: uniq("grp")})
    server = Factory.create!(:server, %{name: uniq("ca-reset-srv")})

    # VM restarted mid-month: counter climbs, resets to a small value, climbs again.
    sample!(project, server, ~U[2026-07-05 00:00:00.000000Z], 90_000_000, 400)
    sample!(project, server, ~U[2026-07-20 00:00:00.000000Z], 5_000_000, 400)

    [row] = Aggregator.usage_by_project(@jul_start, @jul_end)
    # MAX-MIN = 90e6-5e6 = 85e6 → 85 s. GREATEST(...,0) guarantees non-negative.
    assert row.cpu_seconds >= 0.0
  end

  test "rollup persists a per-mission-group recharge row and is idempotent" do
    group = uniq("solo")
    project = Factory.create!(:project, %{slug: uniq("ca-roll"), mission_group: group})
    server = Factory.create!(:server, %{name: uniq("ca-roll-srv")})

    # A live replica so declared_ram_by_group sees the group (8 GB limit).
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project.id,
        server_id: server.id,
        health: :ok,
        last_heartbeat_at: DateTime.utc_now(),
        cgroup_mem_limit_mb: 8192,
        cgroup_cpu_usage_usec: 61_000_000
      },
      authorize?: false
    )
    |> Ash.create!()

    sample!(project, server, ~U[2026-07-02 00:00:00.000000Z], 1_000_000, 500)
    sample!(project, server, ~U[2026-07-30 00:00:00.000000Z], 61_000_000, 500)

    assert {:ok, %{month: "2026-07", groups: n}} = CostAllocationRollup.run("2026-07")
    assert n >= 1

    {:ok, [row]} = CostAllocation.for_period(~D[2026-07-01], authorize?: false)
    assert row.mission_group == group
    assert_in_delta row.cpu_seconds, 60.0, 0.001
    # Sole non-absorbed group → the whole 260 EUR compute pool = 26_000 cents.
    assert row.monthly_cost_cents == 26_000
    # Only 2 samples (< min 100) → declared-RAM basis.
    assert row.source_snapshot_json["weight_basis"] == "declared"

    # Re-run: upsert in place, not a duplicate.
    assert {:ok, _} = CostAllocationRollup.run("2026-07")
    {:ok, rows} = CostAllocation.for_period(~D[2026-07-01], authorize?: false)
    assert length(rows) == 1
  end
end

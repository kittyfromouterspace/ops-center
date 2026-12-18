defmodule OpsCenter.Jobs.ReplicaUsageSamplePrunerTest do
  @moduledoc """
  2026-11-07: raw replica_usage_samples are kept 40 days, and every closed
  month is stored per project (project_usage_months) BEFORE any of its raw
  rows are deleted, so project_usage_monthly answers the same afterwards.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.CostAllocation.Aggregator
  alias OpsCenter.CostAllocation.Period
  alias OpsCenter.CostAllocation.ProjectUsageMonth
  alias OpsCenter.Domain.ReplicaUsageSample
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.ReplicaUsageSamplePruner

  # cutoff = now - 40 d = 2026-09-28 12:00Z
  @now ~U[2026-11-07 12:00:00.000000Z]

  defp sample!(project, server, at, cpu_usec) do
    {:ok, s} =
      ReplicaUsageSample.create(
        %{
          project_id: project.id,
          server_id: server.id,
          placement_name: "default",
          sampled_at: at,
          cgroup_cpu_usage_usec: cpu_usec,
          cgroup_mem_used_mb: 500,
          cgroup_mem_anon_mb: 400,
          cgroup_mem_peak_mb: 600
        },
        authorize?: false
      )

    s
  end

  defp raw_count, do: OpsCenter.Repo.aggregate(ReplicaUsageSample, :count)

  defp month(label), do: elem(Period.resolve(label), 1)

  setup do
    project = Factory.create!(:project, %{slug: "prune-#{System.unique_integer([:positive])}"})
    server = Factory.create!(:server)

    sample!(project, server, ~U[2026-08-02 00:00:00.000000Z], 1_000_000)
    sample!(project, server, ~U[2026-08-30 00:00:00.000000Z], 61_000_000)
    sample!(project, server, ~U[2026-09-20 00:00:00.000000Z], 100_000_000)
    sample!(project, server, ~U[2026-09-29 00:00:00.000000Z], 130_000_000)
    sample!(project, server, ~U[2026-10-20 00:00:00.000000Z], 200_000_000)

    %{project: project}
  end

  test "stores each closed month first, then deletes only raw rows older than 40 days", %{
    project: project
  } do
    aug_before = Aggregator.usage_by_project(month("2026-08").start_dt, month("2026-08").end_dt)
    sep_before = Aggregator.usage_by_project(month("2026-09").start_dt, month("2026-09").end_dt)

    assert {:ok, %{closed: ["2026-08", "2026-09"], pruned: 3}} =
             ReplicaUsageSamplePruner.run(@now)

    assert raw_count() == 2

    # The stored months answer exactly what raw answered before the prune.
    assert Aggregator.usage_for_period(month("2026-08"), @now) == aug_before
    assert Aggregator.usage_for_period(month("2026-09"), @now) == sep_before
    assert [%{slug: slug, sample_count: 2}] = Aggregator.usage_for_period(month("2026-08"), @now)
    assert slug == project.slug

    # Idempotent: nothing left to store or delete.
    assert {:ok, %{closed: [], pruned: 0}} = ReplicaUsageSamplePruner.run(@now)
  end

  test "a stored month is never re-aggregated from a pruned window" do
    ReplicaUsageSamplePruner.run(@now)
    {:ok, [stored]} = ProjectUsageMonth.for_period(~D[2026-09-01], authorize?: false)

    # September's raw rows are now partly gone; close_month must keep the stored row.
    assert [%{cpu_seconds: cpu}] = Aggregator.close_month(month("2026-09"), @now)
    assert cpu == stored.cpu_seconds
  end

  test "the in-progress month is computed live and never stored" do
    assert [_] = Aggregator.close_month(month("2026-10"), ~U[2026-10-25 00:00:00Z])
    refute Aggregator.stored?(month("2026-10"))
  end

  test "if storing a month fails, nothing is deleted" do
    # Make storing fail by hiding the table it writes to.
    OpsCenter.Repo.query!("ALTER TABLE project_usage_months RENAME TO project_usage_months_gone")

    assert_raise Ash.Error.Unknown, fn -> ReplicaUsageSamplePruner.run(@now) end

    OpsCenter.Repo.query!("ALTER TABLE project_usage_months_gone RENAME TO project_usage_months")
    assert raw_count() == 5
  end
end

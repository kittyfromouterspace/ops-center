defmodule OpsCenter.Jobs.SampleReplicaUsageTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.ReplicaUsageSample
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.SampleReplicaUsage

  require Ash.Query

  defp heartbeat!(project, server, attrs) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      Map.merge(
        %{
          project_id: project.id,
          server_id: server.id,
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!()
  end

  defp samples_for(project) do
    ReplicaUsageSample
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read!(authorize?: false)
  end

  defp uniq(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  describe "perform/1" do
    test "records a sample for a fresh replica carrying cgroup data" do
      project = Factory.create!(:project, %{slug: uniq("sru")})
      server = Factory.create!(:server, %{name: uniq("sru-srv")})

      heartbeat!(project, server, %{
        vm_name: "vm-a",
        cgroup_cpu_usage_usec: 1_000_000,
        cgroup_mem_used_mb: 512,
        cgroup_io_read_bytes: 2048,
        cgroup_oom_kill: 0
      })

      assert :ok = SampleReplicaUsage.perform(%Oban.Job{})

      assert [sample] = samples_for(project)
      assert sample.cgroup_cpu_usage_usec == 1_000_000
      assert sample.cgroup_mem_used_mb == 512
      assert sample.cgroup_io_read_bytes == 2048
      assert sample.placement_name == "default"
    end

    test "skips a replica with no cgroup data (in-VM-only heartbeat)" do
      project = Factory.create!(:project, %{slug: uniq("sru-nocgroup")})
      server = Factory.create!(:server, %{name: uniq("sru-nocgroup-srv")})

      # No cgroup_* fields — an in-VM heartbeat the Fusebox pump never enriched.
      heartbeat!(project, server, %{vm_name: "vm-b", mem_used_mb: 100})

      assert :ok = SampleReplicaUsage.perform(%Oban.Job{})
      assert samples_for(project) == []
    end

    test "skips a stale replica whose cgroup counters are frozen" do
      project = Factory.create!(:project, %{slug: uniq("sru-stale")})
      server = Factory.create!(:server, %{name: uniq("sru-stale-srv")})

      heartbeat!(project, server, %{
        vm_name: "vm-c",
        last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -10),
        cgroup_cpu_usage_usec: 5_000_000,
        cgroup_mem_used_mb: 256
      })

      assert :ok = SampleReplicaUsage.perform(%Oban.Job{})
      assert samples_for(project) == []
    end

    test "two samples at the same instant collapse to one (identity dedup)" do
      project = Factory.create!(:project, %{slug: uniq("sru-idem")})
      server = Factory.create!(:server, %{name: uniq("sru-idem-srv")})
      at = DateTime.truncate(DateTime.utc_now(), :second)

      base = %{
        project_id: project.id,
        server_id: server.id,
        placement_name: "default",
        sampled_at: at,
        cgroup_cpu_usage_usec: 3_000_000,
        cgroup_mem_used_mb: 300
      }

      # A retried Oban tick (or a straddled-second re-run) re-inserting the same
      # (project, server, placement, sampled_at) is a no-op upsert, not a second row.
      assert {:ok, _} = ReplicaUsageSample.create(base, authorize?: false)

      assert {:ok, _} =
               ReplicaUsageSample.create(%{base | cgroup_mem_used_mb: 999}, authorize?: false)

      assert length(samples_for(project)) == 1
    end
  end
end

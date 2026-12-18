defmodule OpsCenter.ControlPlane.ReplicaCpuTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.ReplicaCpu
  alias OpsCenter.Domain.ReplicaUsageSample
  alias OpsCenter.Repo

  @now ~U[2026-09-14 12:00:00.000000Z]

  # One sample per minute over the last `minutes`, burning `cores` throughout.
  defp series(minutes, cores) do
    for m <- minutes..0//-1 do
      %{
        sampled_at: DateTime.shift(@now, minute: -m),
        cgroup_cpu_usage_usec: 1_000_000_000 + round((minutes - m) * 60 * cores * 1_000_000)
      }
    end
  end

  describe "cores_from/1" do
    test "a dead VM in a boot loop reads idle (2026-09-14: 0.04 cores for 11h)" do
      cores = ReplicaCpu.cores_from(series(15, 0.04))
      assert_in_delta cores, 0.04, 0.001
      assert ReplicaCpu.idle?(cores)
    end

    test "a busy indexer reads busy" do
      cores = ReplicaCpu.cores_from(series(15, 2.6))
      assert_in_delta cores, 2.6, 0.001
      refute ReplicaCpu.idle?(cores)
    end

    test "nil when the samples span less than ten minutes" do
      assert ReplicaCpu.cores_from(series(5, 0.04)) == nil
    end

    test "nil when the counter went down inside the window — the VM was recreated into a fresh cgroup" do
      rows = [
        %{sampled_at: DateTime.shift(@now, minute: -15), cgroup_cpu_usage_usec: 1_000_000_000},
        %{sampled_at: DateTime.shift(@now, second: -450), cgroup_cpu_usage_usec: 10},
        %{sampled_at: @now, cgroup_cpu_usage_usec: 2_000_000_000}
      ]

      assert ReplicaCpu.cores_from(rows) == nil
    end

    test "nil for no samples; samples without a counter are ignored" do
      assert ReplicaCpu.cores_from([]) == nil

      rows =
        series(15, 2.0) ++
          [%{sampled_at: DateTime.shift(@now, second: 30), cgroup_cpu_usage_usec: nil}]

      assert_in_delta ReplicaCpu.cores_from(rows), 2.0, 0.001
    end
  end

  describe "idle?/1" do
    test "nil is never idle — no evidence must fail closed" do
      refute ReplicaCpu.idle?(nil)
    end
  end

  describe "recent_cores_by_key/2" do
    test "reads each replica's own series and maps a replica without samples to nil" do
      project = OpsCenter.Factory.create!(:project)

      %{rows: [[sid]]} =
        Repo.query!(
          """
          INSERT INTO servers (id, name, hostname, ip_address, wireguard_ip, inserted_at, updated_at)
          VALUES (gen_random_uuid(), 'server-cpu', 'server-cpu', 'server-cpu.test', 'server-cpu.wg',
                  (now() AT TIME ZONE 'utc'), (now() AT TIME ZONE 'utc'))
          RETURNING id
          """,
          []
        )

      server_id = Ecto.UUID.load!(sid)

      for {placement, cores} <- [{"build", 0.04}, {"parse", 2.6}], row <- series(15, cores) do
        attrs =
          Map.merge(row, %{
            project_id: project.id,
            server_id: server_id,
            placement_name: placement
          })

        {:ok, _} = ReplicaUsageSample.create(attrs, authorize?: false)
      end

      build = {project.id, server_id, "build"}
      parse = {project.id, server_id, "parse"}
      ingest = {project.id, server_id, "ingest"}

      result = ReplicaCpu.recent_cores_by_key([build, parse, ingest], now: @now)

      assert ReplicaCpu.idle?(result[build])
      refute ReplicaCpu.idle?(result[parse])
      assert result[ingest] == nil

      assert_in_delta ReplicaCpu.recent_cores(project.id, server_id, "parse", now: @now),
                      2.6,
                      0.001
    end
  end
end

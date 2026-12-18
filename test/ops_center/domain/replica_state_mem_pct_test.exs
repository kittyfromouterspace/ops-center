defmodule OpsCenter.Domain.ReplicaStateMemPctTest do
  @moduledoc """
  B-117 correction: VM memory pressure uses the GUEST-reported figure, NOT the
  host cgroup `anon`. Firecracker charges the guest's own page cache to the host
  cgroup as `anon` (single anonymous mapping, no balloon), so cgroup `anon`
  over-reports VM pressure — build_agent read 81% cgroup while the guest itself
  was at 5%. This guards against re-introducing the cgroup-anon preference.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Domain.ReplicaState

  defp replica(fields),
    do: Map.merge(%{cgroup_mem_anon_mb: nil, cgroup_mem_limit_mb: nil, mem_used_mb: nil, mem_total_mb: nil}, fields)

  describe "mem_pct/1" do
    test "uses the guest-reported memory" do
      r = replica(%{mem_used_mb: 800, mem_total_mb: 1000})
      assert ReplicaState.mem_pct(r) == 80.0
    end

    test "IGNORES host cgroup anon — the build_agent regression: guest 5%, cgroup 81%" do
      r =
        replica(%{
          mem_used_mb: 573,
          mem_total_mb: 11_989,
          cgroup_mem_anon_mb: 10_008,
          cgroup_mem_limit_mb: 12_288
        })

      # Must report the guest's ~5%, NOT the cgroup's ~81% (which is guest page
      # cache Firecracker pins as host anon — not real pressure).
      assert_in_delta ReplicaState.mem_pct(r), 573 / 11_989 * 100, 0.01
      assert ReplicaState.mem_pct(r) < 10.0
    end

    test "nil when the guest hasn't reported (cgroup data alone does not count)" do
      assert ReplicaState.mem_pct(replica(%{cgroup_mem_anon_mb: 900, cgroup_mem_limit_mb: 1000})) ==
               nil

      assert ReplicaState.mem_pct(replica(%{})) == nil
    end
  end

  describe "pressure_summary/1 (B-117 Phase 2.5 PSI tile)" do
    defp psi(fields) do
      Map.merge(
        %{
          psi_cpu_some_avg10: nil,
          psi_mem_some_avg10: nil,
          psi_io_some_avg10: nil,
          cgroup_oom_kill: nil
        },
        fields
      )
    end

    test ":unknown when no PSI data" do
      assert {:unknown, _} = ReplicaState.pressure_summary(psi(%{}))
    end

    test ":ok when all stalls are low (build_agent idle: 0/0/0)" do
      assert {:ok, b} =
               ReplicaState.pressure_summary(
                 psi(%{psi_cpu_some_avg10: 0.0, psi_mem_some_avg10: 0.0, psi_io_some_avg10: 0.0})
               )

      assert b.cpu == 0.0
    end

    test ":warn when a resource crosses the warn threshold" do
      assert {:warn, _} = ReplicaState.pressure_summary(psi(%{psi_io_some_avg10: 8.0}))
    end

    test ":crit when a resource crosses the crit threshold (IO thrash)" do
      assert {:crit, b} =
               ReplicaState.pressure_summary(psi(%{psi_io_some_avg10: 35.0, psi_cpu_some_avg10: 1.0}))

      assert b.io == 35.0
    end

    test "resource_health/1 takes the WORST of disk util, mem util, and PSI stall" do
      # disk fine (12%), mem fine (5%), but IO stalling 35% → crit overall.
      r =
        %{psi_io_some_avg10: 35.0}
        |> psi()
        |> Map.merge(%{
          disk_used_mb: 120,
          disk_total_mb: 1000,
          mem_used_mb: 50,
          mem_total_mb: 1000
        })

      assert {:crit, b} = ReplicaState.resource_health(r)
      assert b.psi_io == 35.0
      assert b.disk == 12.0
    end

    test "resource_health/1 is :ok when every dimension is calm (build_agent idle)" do
      r =
        %{psi_cpu_some_avg10: 0.0, psi_mem_some_avg10: 0.0, psi_io_some_avg10: 0.0}
        |> psi()
        |> Map.merge(%{
          disk_used_mb: 100,
          disk_total_mb: 1000,
          mem_used_mb: 573,
          mem_total_mb: 11_989
        })

      assert {:ok, _} = ReplicaState.resource_health(r)
    end

    test "level is driven by live PSI, not cumulative oom_kill (no permanent red from history)" do
      assert {:ok, b} =
               ReplicaState.pressure_summary(
                 psi(%{
                   psi_cpu_some_avg10: 0.0,
                   psi_mem_some_avg10: 0.0,
                   psi_io_some_avg10: 0.0,
                   cgroup_oom_kill: 3
                 })
               )

      assert b.oom_kill == 3
    end
  end
end

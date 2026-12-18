defmodule OpsCenter.Monitoring.Rules.VmMemoryPressureTest do
  @moduledoc """
  B-150: `VmMemoryPressure` fires on genuine memory *stall* (cgroup PSI
  `memory.pressure some avg10`), not memory *utilization*. A cache-warm but
  fine VM (build_agent idle) must NOT trip; a real reclaim stall must.

  Exercises the pure core (`severity_for/1`, `finding_for/3`) — no DB.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.VmMemoryPressure

  defp replica(fields) do
    Map.merge(
      %{
        health: :ok,
        project_id: "p",
        server_id: "s",
        psi_mem_some_avg10: nil,
        mem_used_mb: nil,
        mem_total_mb: nil,
        mem_available_mb: nil,
        cgroup_oom_kill: nil
      },
      fields
    )
  end

  describe "severity_for/1" do
    test "quiet below the warn stall" do
      assert VmMemoryPressure.severity_for(0.0) == nil
      assert VmMemoryPressure.severity_for(9.9) == nil
    end

    test ":warning at sustained reclaim stall" do
      assert VmMemoryPressure.severity_for(10.0) == :warning
      assert VmMemoryPressure.severity_for(24.9) == :warning
    end

    test ":critical at severe stall" do
      assert VmMemoryPressure.severity_for(25.0) == :critical
      assert VmMemoryPressure.severity_for(80.0) == :critical
    end

    test "nil/non-number is quiet (no PSI data)" do
      assert VmMemoryPressure.severity_for(nil) == nil
    end
  end

  describe "finding_for/3" do
    test "build_agent idle (high guest util, ZERO stall) does not fire — the B-150 point" do
      # 81% cgroup anon / even high guest util means nothing if PSI is ~0.
      r = replica(%{psi_mem_some_avg10: 0.0, mem_used_mb: 11_000, mem_total_mb: 12_000})
      assert VmMemoryPressure.finding_for(r, "build_agent", "server1") == []
    end

    test "no cgroup PSI data → quiet (in-VM-only heartbeat)" do
      r = replica(%{psi_mem_some_avg10: nil, mem_used_mb: 900, mem_total_mb: 1000})
      assert VmMemoryPressure.finding_for(r, "x", "server1") == []
    end

    test "sustained stall fires :warning with guest mem + MemAvailable as context" do
      r =
        replica(%{
          psi_mem_some_avg10: 12.5,
          mem_used_mb: 800,
          mem_total_mb: 1000,
          mem_available_mb: 180
        })

      assert [%Finding{severity: :warning} = f] =
               VmMemoryPressure.finding_for(r, "blog_app", "server2")

      assert f.scope_key == "blog_app/server2"
      assert f.message =~ "PSI mem 12.5%"
      assert f.message =~ "guest mem 80%"
      assert f.message =~ "180 MB MemAvailable"
      assert f.metadata["psi_mem_some_avg10"] == 12.5
      assert f.metadata["guest_mem_available_mb"] == 180
    end

    test "severe stall fires :critical" do
      r = replica(%{psi_mem_some_avg10: 40.0, mem_used_mb: 950, mem_total_mb: 1000})
      assert [%Finding{severity: :critical}] = VmMemoryPressure.finding_for(r, "x", "server1")
    end

    test "a real OOM surfaces: critical stall names the kill count" do
      r =
        replica(%{
          psi_mem_some_avg10: 30.0,
          cgroup_oom_kill: 2,
          mem_used_mb: 990,
          mem_total_mb: 1000
        })

      assert [%Finding{severity: :critical} = f] = VmMemoryPressure.finding_for(r, "x", "server1")
      assert f.message =~ "2 OOM-kill(s)"
      assert f.metadata["oom_kill"] == 2
    end

    test "cumulative oom_kill alone (calm PSI) does NOT pin the alert red" do
      r = replica(%{psi_mem_some_avg10: 0.0, cgroup_oom_kill: 5})
      assert VmMemoryPressure.finding_for(r, "x", "server1") == []
    end
  end
end

defmodule OpsCenter.Domain.MaintenancePlanTest do
  @moduledoc """
  B-1539 slice 1 — the CONTRACT between the live gatherer and the pure planner.

  `Planner` is pure and exhaustively unit-tested, which is exactly what makes
  this test necessary. A pure function keeps passing its own tests while reading
  keys nothing sets: `observe/0` could rename `sole_replica_projects`, stop
  populating `updates`, or hand back string keys, and every planner test would
  stay green while every real plan came back "converged" on a host that needed a
  reboot. That failure is silent and reads as good news, which is the worst shape
  a maintenance tool can fail in.

  So this asserts the seam itself, against real rows.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.MaintenancePlan
  alias OpsCenter.Domain.Server
  alias OpsCenter.Maintenance.Planner

  # Every key Planner.plan/2 reads off a host observation. If the planner grows a
  # new input, this list is where the gatherer is reminded to supply it.
  @required_host_keys [
    :server,
    :status,
    :class,
    :collected_at,
    :kernel_stale,
    :reboot_required,
    :updates,
    :sole_replica_projects,
    :builds_in_flight,
    :runs_patroni
  ]

  defp seed_server(name, metadata \\ %{"class" => "compute"}) do
    n = :erlang.phash2(name, 200) + 20

    Server.create!(
      %{
        name: name,
        hostname: name,
        ip_address: "10.77.#{n}.1",
        wireguard_ip: "10.80.#{n}.1",
        status: :online,
        metadata: metadata
      },
      authorize?: false
    )
  end

  defp seed_fact(name, updates, collected_at \\ DateTime.utc_now()) do
    HostFact.upsert_for_server!(
      %{
        server_name: name,
        collected_at: collected_at,
        updates: updates,
        services: %{},
        pools: %{},
        datasets: %{},
        mounts: %{}
      },
      authorize?: false
    )
  end

  describe "observe/0 produces exactly what the planner consumes" do
    test "every required key is present, and the plan is computable from it" do
      name = "server#{System.unique_integer([:positive])}"

      seed_server(name)

      seed_fact(name, %{
        "package_scan_age_s" => 600,
        "services_need_restart" => ["fusebox.service"],
        "kernel_running" => "7.0.0-31-generic",
        "kernel_installed" => "7.0.0-31-generic"
      })

      {hosts, fleet} = MaintenancePlan.observe()
      host = Enum.find(hosts, &(&1.server == name))

      assert host, "observe/0 did not return the seeded server"

      for key <- @required_host_keys do
        assert Map.has_key?(host, key),
               "observe/0 is missing #{inspect(key)}, which Planner.plan/2 reads"
      end

      # The fleet context the ordering rules key on.
      assert Map.has_key?(fleet, :now)
      assert Map.has_key?(fleet, :patroni)
      assert Map.has_key?(fleet, :peers)
      assert is_list(fleet.peers)

      # And the seam actually works end to end: a real row produces a real plan.
      plan = Planner.plan(host, fleet)
      assert plan["rung"] == "restart_units"
      assert plan["server"] == name
    end

    test "a server with no host fact at all is BLOCKED, not silently converged" do
      name = "server#{System.unique_integer([:positive])}"
      seed_server(name)

      {hosts, fleet} = MaintenancePlan.observe()
      host = Enum.find(hosts, &(&1.server == name))
      plan = Planner.plan(host, fleet)

      assert "no_host_fact" in Enum.map(plan["blockers"], & &1["blocker"])
      refute plan["actionable"]
    end

    test "runs_patroni comes from declared capabilities, not the live cluster view" do
      # The planner must know a host runs Patroni even when Patroni is down —
      # deriving it from the cluster view made the patroni_unreachable blocker
      # unreachable in production.
      name = "server#{System.unique_integer([:positive])}"
      seed_server(name, %{"class" => "compute", "capabilities" => ["firecracker", "postgres"]})
      seed_fact(name, %{"package_scan_age_s" => 60})

      {hosts, _fleet} = MaintenancePlan.observe()
      assert Enum.find(hosts, &(&1.server == name)).runs_patroni == true
    end

    test "a host with no postgres capability does not claim to run Patroni" do
      name = "server#{System.unique_integer([:positive])}"
      seed_server(name, %{"class" => "build_hosts", "capabilities" => ["firecracker", "runner"]})
      seed_fact(name, %{"package_scan_age_s" => 60})

      {hosts, _fleet} = MaintenancePlan.observe()
      assert Enum.find(hosts, &(&1.server == name)).runs_patroni == false
    end

    test "the host class is carried through from Server.metadata" do
      name = "server#{System.unique_integer([:positive])}"
      seed_server(name, %{"class" => "db_voters"})
      seed_fact(name, %{"package_scan_age_s" => 60})

      {hosts, _fleet} = MaintenancePlan.observe()
      host = Enum.find(hosts, &(&1.server == name))

      # The class drives the compute-pair and quorum rules; losing it silently
      # would disable both.
      assert host.class == "db_voters"
    end

    test "an offline server is excluded from planning entirely" do
      name = "server#{System.unique_integer([:positive])}"
      server = seed_server(name)
      Ash.update!(server, %{status: :offline}, action: :update, authorize?: false)

      {hosts, _fleet} = MaintenancePlan.observe()
      refute Enum.any?(hosts, &(&1.server == name))
    end
  end

  describe "plan_host/1" do
    test "an unknown server names what it does know instead of erroring blankly" do
      out = MaintenancePlan.plan_host("definitely-not-a-server")

      assert out["error"] =~ "unknown server"
      assert is_list(out["known_servers"])
    end
  end

  describe "server_from_node/1" do
    test "maps a builder node name back to its host via the fc-bridge octet" do
      # claimed_by is `build_agent_<12hex>@<ip>`; 172.20.<N>.x is serverN.
      assert MaintenancePlan.server_from_node("build_agent_a15efe9c7bba@172.20.6.24") ==
               "server6"

      assert MaintenancePlan.server_from_node("build_agent_deadbeef0000@172.20.4.11") ==
               "server4"
    end

    test "an unparseable or absent node is attributed to NO host" do
      # Over-reporting an in-flight build would defer a host that is actually
      # free, so an unknown claimant is counted against nobody.
      assert MaintenancePlan.server_from_node(nil) == nil
      assert MaintenancePlan.server_from_node("") == nil
      assert MaintenancePlan.server_from_node("build_agent@10.80.4.1") == nil
    end
  end
end

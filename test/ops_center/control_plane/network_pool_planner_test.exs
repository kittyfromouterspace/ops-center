defmodule OpsCenter.ControlPlane.NetworkPoolPlannerTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ControlPlane.NetworkPoolPlanner, as: Planner
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.ServerNetworkPool
  alias OpsCenter.Factory

  # server4's fc-bridge /24 network address as an integer, for carve_base tests.
  @server4_subnet 172 * 0x1000000 + 20 * 0x10000 + 4 * 0x100 + 0

  describe "sizing (pure)" do
    test "usable_for / block_span match the CIDR arithmetic" do
      assert Planner.block_span(29) == 8
      assert Planner.usable_for(29) == 6
      assert Planner.block_span(28) == 16
      assert Planner.usable_for(28) == 14
      assert Planner.usable_for(27) == 30
    end

    # B-798: raised 6 -> 14 on 2026-07-29. Six slots could not absorb the
    # exclusions applied before derive_ip picks (reserved_ips/1,
    # outgoing_sibling_ips/3, and one slot per co-located sibling), making
    # {:error, :pool_exhausted} reachable.
    test "target_usable is 14 per placement, min_usable is 2 (floor >= 1)" do
      assert Planner.target_usable(1) == 14
      assert Planner.target_usable(2) == 28
      assert Planner.min_usable(1) == 2
      assert Planner.min_usable(2) == 4
      # count 0 (no placements) is treated as a single VM.
      assert Planner.target_usable(0) == 14
    end

    test "target_prefix: 1 -> /28, 2 -> /27, 3+ -> /26" do
      assert Planner.target_prefix(1) == 28
      assert Planner.target_prefix(2) == 27
      assert Planner.target_prefix(3) == 26
      assert Planner.target_prefix(4) == 26
    end

    # The constant is NOT freely tunable: blocks are powers of two, so a target
    # must clear a usable_for/1 step or it silently buys the next block up. At 16
    # a single placement would need a /27 and a co-located pair a /26 — six /27s
    # then consume .32-.223 and no aligned /26 base remains, so carve_base/7
    # returns nil and the hourly backstop logs a warning and does nothing.
    # This pins the headroom that makes 14 the right step.
    test "14 is the largest constant that keeps a single placement inside a /28" do
      assert Planner.usable_for(28) == 14, "a /28 must still clear the target exactly"

      refute Planner.usable_for(29) >= 14,
             "a /29 must NOT clear it — otherwise the pools would not widen at all"
    end

    test "placement_count is the co-located count on a host, at least 1" do
      placements = [
        %{server_name: "server4"},
        %{server_name: "server4"},
        %{server_name: "server6"}
      ]

      assert Planner.placement_count(placements, "server4") == 2
      assert Planner.placement_count(placements, "server6") == 1
      # a host with no placement rows still runs one VM.
      assert Planner.placement_count(placements, "server5") == 1
      assert Planner.placement_count([], "server4") == 1
    end
  end

  describe "carve_base (pure)" do
    test "skips the low block holding the .11/.12 statics and returns the first free /29" do
      # No pools, no projects: first aligned /29 is .8, but it holds build_agent
      # (.11) + ops_center (.12) statics, so the carve lands on .16.
      assert Planner.carve_base(@server4_subnet, 8, "srv", [], []) ==
               @server4_subnet + 16
    end

    test "returns a block disjoint from an existing pool" do
      pool = %{server_id: "srv", base_ip: "172.20.4.16", prefix_len: 29, pool_size: 6}
      # .8 holds statics, .16 is taken by the pool (footprint .16-.23), so .24.
      assert Planner.carve_base(@server4_subnet, 8, "srv", [pool], []) ==
               @server4_subnet + 24
    end

    test "a /28 is 16-aligned and skips /29s in its span" do
      pools = [
        %{server_id: "srv", base_ip: "172.20.4.16", prefix_len: 29, pool_size: 6},
        %{server_id: "srv", base_ip: "172.20.4.24", prefix_len: 29, pool_size: 6}
      ]

      # /28 span 16: .16 overlaps both /29s -> next aligned .32.
      assert Planner.carve_base(@server4_subnet, 16, "srv", pools, []) ==
               @server4_subnet + 32
    end

    test "pools on OTHER servers do not constrain this server's carve" do
      other = %{server_id: "other", base_ip: "172.20.4.16", prefix_len: 29, pool_size: 6}
      assert Planner.carve_base(@server4_subnet, 8, "srv", [other], []) == @server4_subnet + 16
    end

    test "a project's static vm_ip in the subnet is excluded from the carve" do
      # Reserve .17 (inside the .16 /29 block) -> that block is unusable -> .24.
      projects = [%{vm_ip: "172.20.4.17"}]
      assert Planner.carve_base(@server4_subnet, 8, "srv", [], projects) == @server4_subnet + 24
    end
  end

  describe "reconcile_all — create" do
    test "creates a /28 for a single-placement project, avoiding the static block" do
      Factory.create!(:server, %{name: "server4"})
      project = Factory.create!(:project, %{target_servers: ["server4"], vm_ip: nil})

      assert {:ok, results} = Planner.reconcile_all()
      assert Enum.any?(results, &match?({:created, _}, &1))

      [pool] = pools_for(project.id)
      assert pool.base_ip == "172.20.4.16"
      assert pool.prefix_len == 28
      assert pool.pool_size == 14
    end

    test "creates a /27 for a 2-placement (co-located) project" do
      Factory.create!(:server, %{name: "server6"})
      project = Factory.create!(:project, %{target_servers: ["server6"], vm_ip: nil})
      placement!(project.id, "server6", "build")
      placement!(project.id, "server6", "parse")

      assert {:ok, _} = Planner.reconcile_all()

      [pool] = pools_for(project.id)
      assert pool.prefix_len == 27
      assert pool.pool_size == 30
    end

    test "covers a server bound only by a placement, not target_servers" do
      Factory.create!(:server, %{name: "server4"})
      Factory.create!(:server, %{name: "server6"})
      project = Factory.create!(:project, %{target_servers: ["server4"], vm_ip: nil})
      placement!(project.id, "server6", "build")

      assert {:ok, _} = Planner.reconcile_all()

      servers = project.id |> pools_for() |> Enum.map(& &1.base_ip)
      # one pool on server4 (.104) and one on server6 (.106).
      assert Enum.any?(servers, &String.starts_with?(&1, "172.20.4."))
      assert Enum.any?(servers, &String.starts_with?(&1, "172.20.6."))
    end

    test "covers a server declared only by the composition (materialization on), no placement rows" do
      Factory.create!(:server, %{name: "server4"})
      Factory.create!(:server, %{name: "server7"})
      # The 2026-07-20 server7 onboarding shape: composition binds build to
      # server7, materialization on, but NO Placement rows yet and server7 not in
      # target_servers. The pool must still be provisioned from the composition.
      project =
        Factory.create!(:project, %{
          target_servers: ["server4"],
          vm_ip: nil,
          config: %{"placement_materialization" => "on"},
          composition: [%{"name" => "build", "role" => "build", "servers" => ["server7"]}]
        })

      assert {:ok, _} = Planner.reconcile_all()

      bases = project.id |> pools_for() |> Enum.map(& &1.base_ip)
      assert Enum.any?(bases, &String.starts_with?(&1, "172.20.7."))
    end

    test "does NOT provision a composition server when materialization is off" do
      Factory.create!(:server, %{name: "server4"})
      Factory.create!(:server, %{name: "server7"})

      project =
        Factory.create!(:project, %{
          target_servers: ["server4"],
          vm_ip: nil,
          config: %{},
          composition: [%{"name" => "build", "role" => "build", "servers" => ["server7"]}]
        })

      assert {:ok, _} = Planner.reconcile_all()

      bases = project.id |> pools_for() |> Enum.map(& &1.base_ip)
      refute Enum.any?(bases, &String.starts_with?(&1, "172.20.7."))
    end

    test "two new projects on the same server get disjoint blocks in one run" do
      Factory.create!(:server, %{name: "server4"})
      a = Factory.create!(:project, %{target_servers: ["server4"], vm_ip: nil})
      b = Factory.create!(:project, %{target_servers: ["server4"], vm_ip: nil})

      assert {:ok, _} = Planner.reconcile_all()

      [pa] = pools_for(a.id)
      [pb] = pools_for(b.id)
      assert pa.base_ip != pb.base_ip
    end

    test "skips bare-metal projects (they run on the host, not a pool IP)" do
      Factory.create!(:server, %{name: "server4"})

      project =
        Factory.create!(:project, %{target_servers: ["server4"], deploy_strategy: :bare_metal})

      assert {:ok, _} = Planner.reconcile_all()
      assert pools_for(project.id) == []
    end
  end

  describe "reconcile_all — widen / idempotency" do
    test "widens an under-sized pool when a second placement appears" do
      Factory.create!(:server, %{name: "server4"})
      project = Factory.create!(:project, %{target_servers: ["server4"], vm_ip: nil})

      # Existing single-placement /29 pool.
      Factory.create!(:server_network_pool, %{
        project_id: project.id,
        server_id: server_id("server4"),
        base_ip: "172.20.4.16",
        prefix_len: 29,
        pool_size: 6
      })

      placement!(project.id, "server4", "web")
      placement!(project.id, "server4", "ingest")

      assert {:ok, results} = Planner.reconcile_all()
      assert Enum.any?(results, &match?({:widened, _}, &1))

      [pool] = pools_for(project.id)
      assert pool.prefix_len == 27
      assert pool.pool_size == 30

      # B-798: .16 is NOT aligned to a /27 (span 32), so this fixture now
      # re-carves rather than growing in place. Assert the property that
      # matters — the new block is aligned to its own span — rather than a
      # specific address, which only held under the old prefix.
      base = pool.base_ip |> String.split(".") |> List.last() |> String.to_integer()
      assert rem(base, 32) == 0, "a /27 block must be aligned to a 32-address boundary"
    end

    # The in-place preference still exists; it just needs a base that IS aligned
    # to the wider span. Pinned separately so raising the sizing constant cannot
    # quietly turn every widen into a move without a test noticing.
    test "grows in place when the existing base is aligned to the wider block" do
      Factory.create!(:server, %{name: "server4"})
      project = Factory.create!(:project, %{target_servers: ["server4"], vm_ip: nil})

      Factory.create!(:server_network_pool, %{
        project_id: project.id,
        server_id: server_id("server4"),
        base_ip: "172.20.4.32",
        prefix_len: 28,
        pool_size: 14
      })

      placement!(project.id, "server4", "web")
      placement!(project.id, "server4", "ingest")

      assert {:ok, results} = Planner.reconcile_all()
      assert Enum.any?(results, &match?({:widened, _}, &1))

      [pool] = pools_for(project.id)
      assert pool.prefix_len == 27
      assert pool.base_ip == "172.20.4.32", "aligned base must grow in place, not move"
    end

    test "leaves a correctly-sized pool untouched and is idempotent" do
      Factory.create!(:server, %{name: "server4"})
      project = Factory.create!(:project, %{target_servers: ["server4"], vm_ip: nil})

      assert {:ok, _} = Planner.reconcile_all()
      [first] = pools_for(project.id)

      assert {:ok, results} = Planner.reconcile_all()
      assert Enum.all?(results, &match?({:unchanged, _}, &1))
      [second] = pools_for(project.id)
      assert first.base_ip == second.base_ip
      assert first.pool_size == second.pool_size
    end
  end

  # --- helpers ---

  defp placement!(project_id, server_name, name) do
    Placement.create(%{project_id: project_id, server_name: server_name, name: name},
      authorize?: false
    )
  end

  defp pools_for(project_id) do
    ServerNetworkPool
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&(&1.project_id == project_id))
  end

  defp server_id(name) do
    OpsCenter.Domain.Server
    |> Ash.read!(authorize?: false)
    |> Enum.find(&(&1.name == name))
    |> Map.get(:id)
  end
end

defmodule OpsCenter.Domain.NetworkPoolColocatedIpTest do
  @moduledoc """
  B-1437: co-located placements must never be assigned the same fc-bridge IP.

  `assign_distinct/6` guarantees distinct addresses only WITHIN ONE CALL, but
  co-located placements are actuated in SEPARATE calls minutes apart. The second
  call therefore never looked up where its sibling *is* — it re-derived where the
  sibling *would be*, against a `reserved` set that shrinks as the previous
  version's VMs are reaped, and excluded a phantom.

  Observed on server7 2026-09-08: `example-app-build-93c73cec9d51` and
  `example-app-parse-93c73cec9d51` both ran on `172.20.7.44`. `parse` lost the
  ARP fight, went unreachable as 1 of the 6 lakehouse lock nodes, and kept
  reporting healthy the entire time — the reconciler recreated it onto `.44`
  again on demand, so the collision was deterministic rather than a race.

  These tests drive the real `resolve_ip/4` (pool + placements + replica rows),
  because the bug lived in the INTERACTION between the derivation and its
  time-varying inputs — not in either half alone.
  """
  use OpsCenter.DataCase, async: false

  import OpsCenter.Factory

  alias OpsCenter.Domain.NetworkPool
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.ReplicaState

  @version String.duplicate("a", 64)
  @old_version String.duplicate("b", 64)

  # Mirrors example_app's real server7 block: base .32, 30 usable (.33 – .62).
  @base_ip "172.20.7.32"
  @pool_size 30

  defp placement!(project, server, name) do
    Placement
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: project.id, server_name: server.name, name: name},
      authorize?: false
    )
    |> Ash.create!()
  end

  defp replica!(project, server, placement, version, ip) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project.id,
        server_id: server.id,
        placement_name: placement,
        observed_version: version,
        observed_ip: ip,
        health: :ok,
        vm_name: "example-app-#{placement}-#{String.slice(version, 0, 12)}"
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  setup do
    project = create!(:project, %{slug: "np-colo-#{System.unique_integer([:positive])}"})
    server = create!(:server, %{name: "np-colo-srv-#{System.unique_integer([:positive])}"})

    create!(:server_network_pool, %{
      project_id: project.id,
      server_id: server.id,
      base_ip: @base_ip,
      prefix_len: 27,
      pool_size: @pool_size
    })

    # The server7 shape: two named, co-located placements, no "default".
    placement!(project, server, "build")
    placement!(project, server, "parse")

    %{project: project, server: server}
  end

  describe "held_placement_ips/3" do
    test "maps each placement to the address it is observed to hold", ctx do
      replica!(ctx.project, ctx.server, "build", @version, "172.20.7.44")
      replica!(ctx.project, ctx.server, "parse", @version, "172.20.7.51")

      assert %{"build" => "172.20.7.44", "parse" => "172.20.7.51"} =
               NetworkPool.held_placement_ips(ctx.project.id, ctx.server.id, @version)
    end

    test "omits a sibling running a DIFFERENT version — blue-green must still move it", ctx do
      replica!(ctx.project, ctx.server, "build", @old_version, "172.20.7.44")

      held = NetworkPool.held_placement_ips(ctx.project.id, ctx.server.id, @version)

      refute Map.has_key?(held, "build"),
             "an outgoing VM's address must not be handed back to its own successor (B-780)"
    end
  end

  describe "resolve_ip/4 — the co-located collision" do
    # Reproduces the bug hash-independently. Asserting "parse != some fixed IP"
    # would pass by luck on the old code, because the phantom exclusion only
    # HANDS OVER the sibling's address when the modulo happens to land there.
    # So: find the address parse actually wants, then put build on it. Under the
    # old code parse excluded a re-derived guess for build (not build's real
    # address) and took it anyway; under the fix parse must move.
    test "a sibling's LIVE address is never offered to the other placement", ctx do
      # What parse picks while build holds an address parse does not want.
      replica!(ctx.project, ctx.server, "build", @version, "172.20.7.62")

      assert {:ok, wanted} =
               NetworkPool.resolve_ip(ctx.project.id, ctx.server.id, @version, "parse")

      refute wanted == "172.20.7.62", "precondition: the two must start apart"

      # Now build is actually sitting on exactly that address.
      replica!(ctx.project, ctx.server, "build", @version, wanted)

      assert {:ok, parse_ip} =
               NetworkPool.resolve_ip(ctx.project.id, ctx.server.id, @version, "parse")

      refute parse_ip == wanted,
             "parse must not be assigned the address build is actually serving from"
    end

    test "an existing duplicate self-heals: the earlier sibling keeps it, the later moves", ctx do
      # The exact broken production state — both VMs on .44.
      replica!(ctx.project, ctx.server, "build", @version, "172.20.7.44")
      replica!(ctx.project, ctx.server, "parse", @version, "172.20.7.44")

      assert {:ok, "172.20.7.44"} =
               NetworkPool.resolve_ip(ctx.project.id, ctx.server.id, @version, "build")

      assert {:ok, parse_ip} =
               NetworkPool.resolve_ip(ctx.project.id, ctx.server.id, @version, "parse")

      refute parse_ip == "172.20.7.44",
             "re-actuating must break the tie, not pin both siblings to their own bad observation"
    end

    test "a placement alone at its address keeps it — re-actuation is a no-op", ctx do
      # §3.4.1: re-invoking a phase must not move a serving VM's IP.
      replica!(ctx.project, ctx.server, "build", @version, "172.20.7.44")
      replica!(ctx.project, ctx.server, "parse", @version, "172.20.7.51")

      assert {:ok, "172.20.7.44"} =
               NetworkPool.resolve_ip(ctx.project.id, ctx.server.id, @version, "build")

      assert {:ok, "172.20.7.51"} =
               NetworkPool.resolve_ip(ctx.project.id, ctx.server.id, @version, "parse")
    end

    test "an outgoing sibling's address is not reused by the incoming VM", ctx do
      replica!(ctx.project, ctx.server, "build", @old_version, "172.20.7.44")

      assert {:ok, build_ip} =
               NetworkPool.resolve_ip(ctx.project.id, ctx.server.id, @version, "build")

      refute build_ip == "172.20.7.44",
             "blue-green requires the incoming VM to coexist with its predecessor (B-780)"
    end

    test "an OUT-OF-POOL observed address is not honoured — a rebase must be able to migrate",
         ctx do
      # .200 is outside the .33-.62 block. Pinning to it would strand the VM
      # outside its own pool forever, and it cannot collide with a candidate
      # anyway, so the derivation must reclaim it.
      replica!(ctx.project, ctx.server, "build", @version, "172.20.7.200")

      assert {:ok, build_ip} =
               NetworkPool.resolve_ip(ctx.project.id, ctx.server.id, @version, "build")

      refute build_ip == "172.20.7.200"
      assert build_ip in NetworkPool.pool_candidates(@base_ip, @pool_size)
    end

    test "cold start with no replica rows still assigns the siblings distinct IPs", ctx do
      assert {:ok, build_ip} =
               NetworkPool.resolve_ip(ctx.project.id, ctx.server.id, @version, "build")

      assert {:ok, parse_ip} =
               NetworkPool.resolve_ip(ctx.project.id, ctx.server.id, @version, "parse")

      refute build_ip == parse_ip,
             "with nothing observed yet, the ordered derivation is the only thing keeping them apart"
    end
  end
end

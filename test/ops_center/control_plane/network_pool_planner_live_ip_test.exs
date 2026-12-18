defmodule OpsCenter.ControlPlane.NetworkPoolPlannerLiveIpTest do
  @moduledoc """
  B-798 step 1: the planner must not carve a block over an address a RUNNING VM
  still holds.

  ## Why this is the prerequisite, not a nice-to-have

  `occupied/5` was pool footprints ∪ statics ∪ `Project.vm_ip`. None of those
  says where VMs actually *are*. So a re-carve could place project A's new block
  over an address project B's running VM still held from the old layout, and
  `reconcile_all/1` would report `:created`/`:widened` cleanly while doing it.

  That is latent while pools are stable. It becomes live the moment
  `@usable_per_placement` changes, because every pool is re-planned at once —
  and `NetworkPoolBackstop` applies plans hourly, unattended, with no dry-run.
  Hence: this lands and deploys BEFORE the sizing constant moves.

  `observed_ip` is Fusebox-reported kernel truth (manifest §1.4), so it is where
  the VMs are rather than where the control plane believes they should be.
  """
  use ExUnit.Case, async: true

  import Bitwise

  alias OpsCenter.ControlPlane.NetworkPoolPlanner, as: Planner

  @server_a "11111111-1111-1111-1111-111111111111"
  @server_b "22222222-2222-2222-2222-222222222222"

  # server4's fc-bridge /24 as an integer base (172.20.4.0).
  defp subnet, do: (172 <<< 24) + (20 <<< 16) + (4 <<< 8)

  defp replica(server_id, ip), do: %{server_id: server_id, observed_ip: ip}

  describe "live_ips_by_server/1" do
    test "groups running VM addresses by server, as integers" do
      live =
        Planner.live_ips_by_server([
          replica(@server_a, "172.20.4.52"),
          replica(@server_a, "172.20.4.65"),
          replica(@server_b, "172.20.5.52")
        ])

      assert MapSet.size(Map.fetch!(live, @server_a)) == 2
      assert MapSet.size(Map.fetch!(live, @server_b)) == 1
      assert MapSet.member?(Map.fetch!(live, @server_a), subnet() + 52)
    end

    test "replicas with no observed_ip are skipped rather than becoming nil entries" do
      live =
        Planner.live_ips_by_server([
          replica(@server_a, nil),
          replica(@server_a, ""),
          replica(@server_a, "172.20.4.52")
        ])

      assert MapSet.size(Map.fetch!(live, @server_a)) == 1
    end

    test "no replicas yields an empty map, not a crash" do
      assert Planner.live_ips_by_server([]) == %{}
    end
  end

  describe "carve_base/7 respects addresses running VMs hold" do
    test "a free block is NOT carved over a running VM's address" do
      # The .8-.15 block already holds the static platform VMs (.11 build_agent,
      # .12 ops_center, .13 chat-vm) via reserved_ints/2, so the first free /29
      # is .16 — which is exactly where blog sits on the live fleet. Put a
      # running VM inside THAT block and assert the planner steps over it.
      live = %{@server_a => MapSet.new([subnet() + 18])}

      without = Planner.carve_base(subnet(), 8, @server_a, [], [], nil, %{})
      with_live = Planner.carve_base(subnet(), 8, @server_a, [], [], nil, live)

      assert without == subnet() + 16,
             "control: the first free /29 is .16 — .8-.15 holds the static platform VMs"

      refute with_live == without,
             "a block containing a running VM's address must not be handed out"

      assert with_live > without
    end

    test "a live address on ANOTHER server does not constrain this server's carve" do
      # Pools are per-server; .104.x and .105.x share no address space.
      live = %{@server_b => MapSet.new([subnet() + 18])}

      assert Planner.carve_base(subnet(), 8, @server_a, [], [], nil, live) ==
               Planner.carve_base(subnet(), 8, @server_a, [], [], nil, %{})
    end

    test "default live_ips preserves the pre-B-798 result exactly" do
      # carve_base/6 is public and used elsewhere; omitting the new argument must
      # be byte-identical to today.
      assert Planner.carve_base(subnet(), 8, @server_a, [], [], nil) ==
               Planner.carve_base(subnet(), 8, @server_a, [], [], nil, %{})
    end

    test "every candidate blocked by live VMs yields nil rather than a bad block" do
      # Fill the whole /24 with live addresses: there is nowhere safe, and the
      # planner must say so instead of overlapping something.
      all = for i <- 0..255, into: MapSet.new(), do: subnet() + i

      assert Planner.carve_base(subnet(), 8, @server_a, [], [], nil, %{@server_a => all}) == nil
    end
  end
end

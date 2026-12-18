defmodule OpsCenter.ControlPlane.HostCapacityTest do
  @moduledoc """
  B-1187 — nothing checked whether a blue-green swap fits in host memory.

  `swap_deploy_opts/4` chose blue-green vs recreate from one input: whether the
  placement holds a sidecar. Host memory was never consulted. The fleet was
  protected only by the coincidence that every placement large enough to matter
  (example_app build 48 GiB, compute 32, parse 16, ingest 16) also declares a
  `sidecar_path` and so already stopped first.

  The arithmetic is kept pure here so the policy is testable without a database,
  and so the B-1183 rule — size from CONFIGURED guest memory, never from RSS —
  is asserted rather than assumed.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.HostCapacity

  describe "decide/1" do
    test "a second generation of a huge placement does not fit server7" do
      # server7 exactly as it stood on 2026-08-21: 128 GiB, build 48 + parse 16
      # already committed, and the build_hosts reserve for Meili + ARC + zram +
      # OS + page cache.
      verdict =
        HostCapacity.decide(%{
          capacity_mb: 128 * 1024,
          committed_mb: 64 * 1024,
          reserve_mb: HostCapacity.reserve_mb(%{metadata: %{"class" => "build_hosts"}}),
          extra_mb: 48 * 1024
        })

      refute verdict.fits?
      assert verdict.headroom_mb < 0
    end

    test "the build_hosts reserve leaves room for the page cache, not just the daemons" do
      # Regression guard on the constant itself. A 16 GiB reserve puts the
      # server7 blue-green case at EXACTLY zero headroom, i.e. "fits" — blessing
      # the very configuration that had just spent the night swapping. The
      # itemised daemons come to ~22 GiB; the rest of the host is page cache for
      # a 199 GiB LMDB index, and that is what makes the indexer fast.
      reserve = HostCapacity.reserve_mb(%{metadata: %{"class" => "build_hosts"}})

      assert reserve >= 22 * 1024,
             "build_hosts reserve must cover Meili + ARC + zram + OS with room for page cache"

      refute HostCapacity.decide(%{
               capacity_mb: 128 * 1024,
               committed_mb: 64 * 1024,
               reserve_mb: reserve,
               extra_mb: 48 * 1024
             }).fits?
    end

    test "a small placement on the same host fits fine" do
      verdict =
        HostCapacity.decide(%{
          capacity_mb: 128 * 1024,
          committed_mb: 64 * 1024,
          reserve_mb: 16 * 1024,
          extra_mb: 4 * 1024
        })

      assert verdict.fits?
      assert verdict.headroom_mb == 44 * 1024
    end

    test "costs ONE extra copy, not two — the outgoing VM is already committed" do
      # committed_mb already counts the running generation, because the placement
      # is assigned to this host. Double-counting it would refuse swaps that fit.
      base = %{capacity_mb: 100 * 1024, committed_mb: 40 * 1024, reserve_mb: 10 * 1024}

      assert HostCapacity.decide(Map.put(base, :extra_mb, 50 * 1024)).fits?
      refute HostCapacity.decide(Map.put(base, :extra_mb, 51 * 1024)).fits?
    end

    test "exactly filling the host still counts as fitting" do
      verdict =
        HostCapacity.decide(%{
          capacity_mb: 64 * 1024,
          committed_mb: 32 * 1024,
          reserve_mb: 16 * 1024,
          extra_mb: 16 * 1024
        })

      assert verdict.fits?
      assert verdict.headroom_mb == 0
    end

    test "the reserve is what keeps the host's own services alive" do
      # Same host, same placement — only the non-guest reserve differs. This is
      # the term B-1183 proved matters: server7 went into swap because ARC,
      # Meilisearch and the page cache had nothing left after the guests.
      inputs = %{capacity_mb: 64 * 1024, committed_mb: 32 * 1024, extra_mb: 16 * 1024}

      assert HostCapacity.decide(Map.put(inputs, :reserve_mb, 8 * 1024)).fits?
      refute HostCapacity.decide(Map.put(inputs, :reserve_mb, 24 * 1024)).fits?
    end
  end

  describe "reserve_mb/1" do
    test "per-class defaults reflect what each class actually runs" do
      # compute carries PostgreSQL + HAProxy + Meili; build hosts carry the
      # indexer; db_voters carry no guests at all.
      assert HostCapacity.reserve_mb(%{metadata: %{"class" => "compute"}}) == 24 * 1024
      assert HostCapacity.reserve_mb(%{metadata: %{"class" => "build_hosts"}}) == 24 * 1024
      assert HostCapacity.reserve_mb(%{metadata: %{"class" => "db_voters"}}) == 3 * 1024
    end

    test "no class reserve may exceed the smallest host in that class" do
      # server3 — the only db_voter — has 3.73 GiB TOTAL. An 8 GiB reserve was
      # larger than the whole machine: inert while nothing schedules guests
      # there, but a constant that exceeds its host reads as negative capacity
      # the moment anything asks, and "negative" is not a number any caller
      # reasons about correctly.
      assert HostCapacity.reserve_mb(%{metadata: %{"class" => "db_voters"}}) <= 3 * 1024,
             "db_voters reserve must fit inside server3's 3.73 GiB"
    end

    test "an explicit per-host override wins over the class default" do
      # server7's real reserve moved when B-1183 cut its ARC cap 24 -> 8 GiB.
      # A fleet-wide constant cannot express that, so the override must win.
      server = %{metadata: %{"class" => "build_hosts", "memory_reserve_gb" => 10}}

      assert HostCapacity.reserve_mb(server) == 10 * 1024
    end

    test "an unknown or missing class still reserves something" do
      # Never zero: a host with no class recorded is the one most likely to be
      # mis-modelled, so it gets the conservative fallback rather than free rein.
      assert HostCapacity.reserve_mb(%{metadata: %{}}) == 16 * 1024
      assert HostCapacity.reserve_mb(%{metadata: %{"class" => "who_knows"}}) == 16 * 1024
      assert HostCapacity.reserve_mb(%{}) == 16 * 1024
    end
  end

  describe "capacity_mb/1" do
    test "reads the host's recorded memory" do
      assert HostCapacity.capacity_mb(%{memory_gb: 128}) == 131_072
    end

    test "is nil when the host does not record memory — the check cannot run" do
      # Callers must treat this as :unknown and fail OPEN. A capacity read that
      # is merely unavailable must never convert every deploy into a recreate.
      refute HostCapacity.capacity_mb(%{memory_gb: nil})
      refute HostCapacity.capacity_mb(%{})
    end
  end

  describe "mode/0" do
    test "defaults to shadow so it cannot change a deploy before it is trusted" do
      # The fleet is already overcommitted on paper — server4 carries ~45 GiB of
      # configured VM memory on a 62 GiB host and runs fine, because most VMs
      # never touch their allocation. Acting on that arithmetic before it is
      # validated would trade real availability for modelled safety.
      assert HostCapacity.mode() == :shadow
    end

    test "only the exact :authoritative atom arms it" do
      Application.put_env(:ops_center, :host_capacity_admission_mode, :authoritative)
      assert HostCapacity.mode() == :authoritative

      Application.put_env(:ops_center, :host_capacity_admission_mode, :on)
      assert HostCapacity.mode() == :shadow
    after
      Application.delete_env(:ops_center, :host_capacity_admission_mode)
    end
  end
end

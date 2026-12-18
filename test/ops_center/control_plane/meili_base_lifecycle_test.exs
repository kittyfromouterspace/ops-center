defmodule OpsCenter.ControlPlane.MeiliBaseLifecycleTest do
  # Pure module — no app env, no I/O.
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.MeiliBaseLifecycle, as: BL

  # Monotonic, lexicographically-sortable hwm (mirrors the real ISO8601-ish id).
  defp hwm(n), do: "snap-" <> String.pad_leading(Integer.to_string(n), 6, "0")

  describe "gc_plan/3" do
    test "keeps every confirmed base and the newest `rollback_budget`, destroys the rest" do
      existing = [hwm(1), hwm(2), hwm(3), hwm(4), hwm(5)]
      # two hosts based on older snapshots
      bases = [hwm(2), hwm(4)]

      %{keep: keep, destroy: destroy} = BL.gc_plan(existing, bases, 1)

      # keep = bases ∪ newest 1 (= hwm(5))
      assert Enum.sort(keep) == Enum.sort([hwm(2), hwm(4), hwm(5)])
      assert Enum.sort(destroy) == Enum.sort([hwm(1), hwm(3)])
      assert keep == Enum.sort(keep, :desc), "keep is newest-first"
    end

    test "NEVER destroys a confirmed base even when it is far older than the rollback budget" do
      existing = Enum.map(1..50, &hwm/1)
      base = hwm(1)

      %{destroy: destroy} = BL.gc_plan(existing, [base], 3)

      refute base in destroy
    end

    test "nil bases (host never received) are ignored" do
      existing = [hwm(1), hwm(2), hwm(3)]
      %{keep: keep, destroy: destroy} = BL.gc_plan(existing, [nil, nil], 1)
      assert keep == [hwm(3)]
      assert Enum.sort(destroy) == Enum.sort([hwm(1), hwm(2)])
    end

    test "a base that no longer exists on the build box is not resurrected" do
      existing = [hwm(2), hwm(3)]
      # host claims a base hwm(1) that the build box no longer has
      %{keep: keep, destroy: destroy} = BL.gc_plan(existing, [hwm(1)], 1)
      assert keep == [hwm(3)]
      assert destroy == [hwm(2)]
    end

    test "rollback_budget 0 keeps only confirmed bases" do
      existing = [hwm(1), hwm(2), hwm(3)]
      %{keep: keep, destroy: destroy} = BL.gc_plan(existing, [hwm(2)], 0)
      assert keep == [hwm(2)]
      assert Enum.sort(destroy) == Enum.sort([hwm(1), hwm(3)])
    end

    test "budget larger than the snapshot count keeps everything" do
      existing = [hwm(1), hwm(2)]
      assert %{keep: keep, destroy: []} = BL.gc_plan(existing, [], 10)
      assert Enum.sort(keep) == Enum.sort(existing)
    end
  end

  describe "safe?/2" do
    test "true when no confirmed base is in the destroy set" do
      plan = %{keep: [hwm(3)], destroy: [hwm(1)]}
      assert BL.safe?(plan, [hwm(3), nil])
    end

    test "false when a destroy would remove a confirmed base (catches a keep-set bug)" do
      plan = %{keep: [hwm(3)], destroy: [hwm(2)]}
      refute BL.safe?(plan, [hwm(2)])
    end
  end

  describe "next_base/3" do
    test "advances to the new hwm only on a confirmed receive" do
      assert BL.next_base(hwm(1), hwm(2), true) == hwm(2)
      assert BL.next_base(hwm(1), hwm(2), false) == hwm(1)
      assert BL.next_base(nil, hwm(1), true) == hwm(1)
      assert BL.next_base(nil, hwm(1), false) == nil
    end
  end

  # --- Acceptance #3: the B-195/B-205 failure-mode regression -----------------
  #
  # Drive many cycles with injected send/recv failures and assert, every cycle:
  #   (a) GC never destroys a host's confirmed base   (the B-195 "base destroyed"),
  #   (b) every confirmed base still exists after GC  (incremental chain intact),
  #   (c) the snapshot count stays bounded            (the B-205 unbounded leak),
  #   (d) a failed host recovers on a later good cycle.
  describe "failure-mode regression (acceptance #3)" do
    # One cycle of the simulated world. `fail_hosts` = hosts whose send/recv fails.
    defp run_cycle(%{snaps: snaps, bases: bases, n: n} = world, budget, fail_hosts) do
      n = n + 1
      hwm = hwm(n)
      snaps = MapSet.put(snaps, hwm)

      # Send to each host from its confirmed base; advance only on success.
      bases =
        Map.new(bases, fn {host, base} ->
          ok? = host not in fail_hosts
          {host, BL.next_base(base, hwm, ok?)}
        end)

      base_list = Map.values(bases)
      plan = BL.gc_plan(MapSet.to_list(snaps), base_list, budget)

      # (a) defensive invariant the live controller asserts before destroying.
      assert BL.safe?(plan, base_list),
             "GC plan would destroy a confirmed base: #{inspect(plan)} bases=#{inspect(base_list)}"

      snaps = MapSet.difference(snaps, MapSet.new(plan.destroy))

      # (b) every confirmed base survived GC → its send -i chain is intact.
      for b <- base_list, not is_nil(b) do
        assert MapSet.member?(snaps, b), "confirmed base #{b} was GC'd (chain broken)"
      end

      %{world | snaps: snaps, bases: bases, n: n}
    end

    test "≥20 cycles with a deterministic failure schedule keep the base intact and bounded" do
      hosts = ["server4", "server5"]
      budget = 2
      world0 = %{snaps: MapSet.new(), bases: Map.new(hosts, &{&1, nil}), n: 0}

      # A gnarly schedule: server4 fails a long run mid-stream (its base must NOT
      # be GC'd while every other host keeps advancing past it), then recovers.
      schedule = fn cycle ->
        cond do
          cycle in 5..14 -> ["server4"]
          cycle in 8..9 -> ["server4", "server5"]
          rem(cycle, 7) == 0 -> ["server5"]
          true -> []
        end
      end

      final =
        Enum.reduce(1..25, world0, fn cycle, world ->
          world = run_cycle(world, budget, schedule.(cycle))

          # (c) bounded: keep-set ≤ distinct bases + budget ≤ hosts + budget.
          assert MapSet.size(world.snaps) <= length(hosts) + budget,
                 "snapshot leak at cycle #{cycle}: #{MapSet.size(world.snaps)} snaps"

          world
        end)

      # (d) recovery: after the long server4 outage (cycles 5–14), later good
      # cycles advance both hosts to the freshest hwm.
      assert final.bases["server4"] == hwm(final.n)
      assert final.bases["server5"] == hwm(final.n)
      # And nothing leaked across all 25 cycles.
      assert MapSet.size(final.snaps) <= length(hosts) + budget
    end

    test "randomized: 200 cycles, random failures, the invariants always hold" do
      hosts = ["server4", "server5", "server6-peer"]
      budget = 1
      :rand.seed(:exsss, {17, 23, 42})
      world0 = %{snaps: MapSet.new(), bases: Map.new(hosts, &{&1, nil}), n: 0}

      Enum.reduce(1..200, world0, fn cycle, world ->
        # each host independently fails ~30% of cycles
        fail = Enum.filter(hosts, fn _ -> :rand.uniform() < 0.3 end)
        world = run_cycle(world, budget, fail)

        assert MapSet.size(world.snaps) <= length(hosts) + budget,
               "snapshot leak at cycle #{cycle}"

        world
      end)
    end
  end
end

defmodule OpsCenter.ControlPlane.MeiliReplicationTransportTest do
  # async: false — toggles the :meili_replication application env.
  use ExUnit.Case, async: false

  alias OpsCenter.ControlPlane.MeiliReplication

  @t4 %{server: "server4", base_dataset: "hot/meili-base-s4"}
  @t5 %{server: "server5", base_dataset: "hot/meili-base-s5"}

  setup do
    prev = Application.get_env(:ops_center, :meili_replication)
    on_exit(fn -> Application.put_env(:ops_center, :meili_replication, prev || []) end)
    :ok
  end

  defp configure(opts) do
    Application.put_env(
      :ops_center,
      :meili_replication,
      Keyword.merge(
        [
          transport_enabled: true,
          build_server: "server6",
          rollback_budget: 2,
          serving_targets: [@t4, @t5]
        ],
        opts
      )
    )
  end

  # A stateful fake of the fusebox RPC surface. World is keyed by base_dataset so a
  # send can be routed to a target without wg-ip mapping. `fail_bases` makes those
  # targets' sends fail; `last_gc_keep` records what the controller asked to keep.
  defp fake_world(fail_bases \\ []) do
    {:ok, pid} =
      Agent.start_link(fn ->
        %{
          snaps: MapSet.new(),
          bases: %{},
          fail: MapSet.new(fail_bases),
          # base_datasets whose :meili_replica_state read should ERROR this cycle
          # (distinct from "never received" = a successful read of received_hwm nil).
          read_fail: MapSet.new(),
          last_keep: nil,
          # B-497: records the recv-side GC calls as {base_dataset, keep}.
          recv_gc: [],
          # B-302: async-cycle state the controller observes/triggers.
          transport_phase: :idle,
          transport_result: nil,
          transport_started_at: nil,
          started: nil,
          # B-454: the opts the controller passed to meili_transport_start (records
          # whether it asked for a live snapshot on a forced ship).
          started_opts: nil,
          # B-297: default watermarks make the gate ship (build ahead of serving, idle).
          wm: %{
            "server6" => %{uid: 100, pending: 0},
            "server4" => %{uid: 1, pending: 0},
            "server5" => %{uid: 1, pending: 0}
          }
        }
      end)

    pid
  end

  defp put_wm(pid, server, wm), do: Agent.update(pid, fn st -> %{st | wm: Map.put(st.wm, server, wm)} end)

  defp fake_rpc(pid) do
    fn server, fun, args, _timeout ->
      case fun do
        :meili_index_watermark ->
          Agent.get(pid, fn st -> {:ok, Map.get(st.wm, server, %{uid: nil, pending: 0})} end)

        _ ->
          Agent.get_and_update(pid, fn st -> handle(fun, args, st) end)
      end
    end
  end

  # B-302: the controller now triggers + observes an async host-local cycle.
  defp handle(:meili_transport_status, _args, st),
    do: {%{phase: st.transport_phase, result: st.transport_result, started_at: st.transport_started_at}, st}

  defp handle(:meili_transport_start, [targets, opts], st),
    do: {{:ok, :started}, %{st | started: targets, started_opts: opts}}

  defp handle(:meili_replica_state, [[base_dataset: base]], st) do
    if MapSet.member?(st.read_fail, base) do
      {{:error, :timeout}, st}
    else
      {%{received_hwm: Map.get(st.bases, base), adopted_hwm: nil}, st}
    end
  end

  defp handle(:meili_snapshot_list, _args, st), do: {MapSet.to_list(st.snaps), st}

  defp handle(:meili_gc_keeping, [keep, _opts], st) do
    kept = MapSet.intersection(st.snaps, MapSet.new(keep))
    destroyed = st.snaps |> MapSet.difference(kept) |> MapSet.to_list()
    {destroyed, %{st | snaps: kept, last_keep: keep}}
  end

  # B-497: recv-side retain-N GC on each serving host (base_dataset opt = the
  # host's recv base). Record it so we can assert every host is pruned.
  defp handle(:meili_gc, [keep, opts], st), do: {[], %{st | recv_gc: [{opts[:base_dataset], keep} | st.recv_gc]}}

  describe "ships-dark gate" do
    test "transport disabled → no-op" do
      configure(transport_enabled: false)

      assert MeiliReplication.transport_once(fn _, _, _, _ -> flunk("must not RPC") end) ==
               {:ok, :disabled}
    end

    test "no targets → no-op" do
      configure(serving_targets: [])

      assert MeiliReplication.transport_once(fn _, _, _, _ -> flunk("must not RPC") end) ==
               {:ok, :no_targets}
    end
  end

  describe "B-302 async trigger (idle → GC + start)" do
    test "ship + builder idle → starts ONE async cycle with the correct per-target args" do
      configure([])
      pid = fake_world()

      assert {:ok, %{started: true}} = MeiliReplication.transport_once(fake_rpc(pid))

      targets = Agent.get(pid, & &1.started)
      assert is_list(targets) and length(targets) == 2

      t4 = Enum.find(targets, &(&1.server == "server4"))
      t5 = Enum.find(targets, &(&1.server == "server5"))
      # each target carries its recv-base dataset, an SSH target, and its confirmed
      # from-base (nil here — no prior receive recorded).
      assert t4.peer_dataset == @t4.base_dataset and t4.ssh_target =~ "root@"
      assert t5.peer_dataset == @t5.base_dataset
      assert t4.from_hwm == nil and t5.from_hwm == nil
    end

    test "a cycle already running → no new cycle started" do
      configure([])
      pid = fake_world()
      Agent.update(pid, &Map.put(&1, :transport_phase, :running))

      assert MeiliReplication.transport_once(fake_rpc(pid)) == {:ok, :transport_in_progress}
      assert Agent.get(pid, & &1.started) == nil
    end

    test "base-aware GC runs (idle) and protects every confirmed base (B-195/B-205 guard)" do
      configure([])
      pid = fake_world()
      # Simulate prior receives + extra snapshots on the build box.
      Agent.update(pid, fn st ->
        %{
          st
          | bases: %{@t4.base_dataset => "1000", @t5.base_dataset => "1001"},
            snaps: MapSet.new(["900", "950", "1000", "1001"])
        }
      end)

      assert {:ok, %{started: true}} = MeiliReplication.transport_once(fake_rpc(pid))

      keep = Agent.get(pid, & &1.last_keep)
      # the confirmed bases must survive the GC, regardless of age
      assert "1000" in keep and "1001" in keep
    end

    test "B-497: recv-side GC runs for EVERY serving host (keep = rollback_budget)" do
      configure([])
      pid = fake_world()

      assert {:ok, %{started: true}} = MeiliReplication.transport_once(fake_rpc(pid))

      recv = Agent.get(pid, & &1.recv_gc)
      # Every serving host's recv base is pruned to the rollback budget (2 here).
      # Without this the recvbase snapshots grow unbounded until the dataset quota
      # fills and receives fail (the server4 corpus freeze, B-497).
      assert {@t4.base_dataset, 2} in recv
      assert {@t5.base_dataset, 2} in recv
    end

    test "a confirmed-base READ FAILURE skips GC entirely (B-453 — never destroy a base a host might still need)" do
      configure([])
      pid = fake_world()
      # server4's confirmed base is an OLD snapshot; server5 has advanced past it,
      # and there are >rollback_budget (2) newer snapshots — so if server4's base
      # were dropped from the keep-set it WOULD be destroyed. Make its read fail.
      Agent.update(pid, fn st ->
        %{
          st
          | bases: %{@t4.base_dataset => "900", @t5.base_dataset => "1001"},
            snaps: MapSet.new(["900", "950", "1000", "1001"]),
            read_fail: MapSet.new([@t4.base_dataset])
        }
      end)

      assert {:ok, %{started: true}} = MeiliReplication.transport_once(fake_rpc(pid))

      # GC skipped: nothing was asked to be kept/destroyed, every snapshot survives
      # — server4's base "900" is NOT destroyed despite being older than the budget.
      assert Agent.get(pid, & &1.last_keep) == nil
      assert Agent.get(pid, & &1.snaps) == MapSet.new(["900", "950", "1000", "1001"])
    end
  end

  describe "snapshot_usage/0 (B-279 acceptance #4 — leak visibility)" do
    test "no RPCs while fully dark (serving_targets empty) → []" do
      configure(serving_targets: [], transport_enabled: false)

      rpc = fn _s, _f, _a, _t -> flunk("must not RPC while dark") end

      assert MeiliReplication.snapshot_usage(rpc) == []
    end

    test "returns build + per-target entries with server/role merged in" do
      configure([])

      rpc = fn _server, :meili_snapshot_usage, [opts], _t ->
        ds = opts[:base_dataset] || "rpool/meili"

        %{
          dataset: ds,
          snapshot_count: 4,
          usedbysnapshots_bytes: 1_073_741_824,
          newest_hwm: "h0007"
        }
      end

      usage = MeiliReplication.snapshot_usage(rpc)

      assert [build | serving] = usage
      assert build.server == "server6" and build.role == :build
      assert Enum.map(serving, & &1.server) == ["server4", "server5"]
      assert Enum.all?(serving, &(&1.role == :serving))
      assert build.snapshot_count == 4 and build.usedbysnapshots_bytes == 1_073_741_824
      # serving entries carry their own recv-base dataset
      assert Enum.map(serving, & &1.dataset) == [@t4.base_dataset, @t5.base_dataset]
    end

    test "an unreadable host yields an error entry rather than vanishing" do
      configure([])

      rpc = fn
        "server6", :meili_snapshot_usage, _a, _t ->
          {:badrpc, :nodedown}

        _s, :meili_snapshot_usage, [opts], _t ->
          %{
            dataset: opts[:base_dataset],
            snapshot_count: 0,
            usedbysnapshots_bytes: 0,
            newest_hwm: nil
          }
      end

      [build | _] = MeiliReplication.snapshot_usage(rpc)
      assert build.server == "server6" and build.role == :build
      assert build.error == true and build.snapshot_count == nil
    end
  end

  describe "B-297 transport_decision/2 (pure watermark gate)" do
    test ":unknown when any watermark is unreadable (skip — never quiesce blind)" do
      assert MeiliReplication.transport_decision(nil, [%{uid: 1, pending: 0}]) == :unknown

      assert MeiliReplication.transport_decision(%{uid: nil, pending: 0}, [%{uid: 1, pending: 0}]) ==
               :unknown

      assert MeiliReplication.transport_decision(%{uid: 5, pending: 0}, [nil]) == :unknown
      assert MeiliReplication.transport_decision(%{uid: 5, pending: 0}, []) == :unknown
    end

    test ":no_change when build is not ahead of the least-current serving host" do
      assert MeiliReplication.transport_decision(%{uid: 5, pending: 0}, [%{uid: 5, pending: 0}]) ==
               :no_change

      # serving ahead (just activated) → still nothing to ship
      assert MeiliReplication.transport_decision(%{uid: 5, pending: 0}, [%{uid: 9, pending: 0}]) ==
               :no_change
    end

    test ":busy when build advanced but a write is mid-flight (don't interrupt)" do
      assert MeiliReplication.transport_decision(%{uid: 9, pending: 3}, [%{uid: 5, pending: 0}]) ==
               :busy
    end

    test ":ship only when build advanced past EVERY serving host and is idle" do
      # one serving host behind → ship
      assert MeiliReplication.transport_decision(
               %{uid: 9, pending: 0},
               [%{uid: 5, pending: 0}, %{uid: 9, pending: 0}]
             ) == :ship

      # all serving hosts current → no_change (min gate, not max)
      assert MeiliReplication.transport_decision(
               %{uid: 9, pending: 0},
               [%{uid: 9, pending: 0}, %{uid: 9, pending: 0}]
             ) == :no_change
    end
  end

  describe "B-297 gate wired into transport_once" do
    # The controller never quiesces directly anymore (B-302 — that's the async
    # host-local cycle). The meaningful guard is: it must not START a cycle.
    test "caught up + fresh bases → :no_change and NEVER starts a cycle" do
      configure([])
      pid = fake_world()
      for s <- ["server6", "server4", "server5"], do: put_wm(pid, s, %{uid: 7, pending: 0})
      # B-460: :no_change now consults the staleness override too, so a
      # genuinely-caught-up fleet needs FRESH bases to stay a no-op.
      put_fresh_bases(pid)

      rpc = guard_no_start(pid, "caught up")
      assert MeiliReplication.transport_once(rpc) == {:ok, :no_change}
      assert Agent.get(pid, & &1.started) == nil
    end

    test "build advanced + idle → starts an async cycle" do
      configure([])
      # default fake watermarks: server6 uid 100 > serving uid 1, pending 0
      pid = fake_world()
      assert {:ok, %{started: true}} = MeiliReplication.transport_once(fake_rpc(pid))
      assert Agent.get(pid, & &1.started)
    end

    test "unreadable build watermark → :unknown, NEVER starts a cycle" do
      configure([])
      pid = fake_world()
      put_wm(pid, "server6", %{uid: nil, pending: 0})

      rpc = guard_no_start(pid, "unknown")
      assert MeiliReplication.transport_once(rpc) == {:ok, :unknown}
      assert Agent.get(pid, & &1.started) == nil
    end

    test "a reseeded target (Meili stopped, nothing received) → forces its full send" do
      # reset_meili_replica stops the host's Meili, so its watermark can't be
      # read. 2026-10-12: that used to read as a blanket :unknown and the full
      # send the reset was for never started.
      configure(transport_max_staleness_ms: to_timeout(hour: 2))
      pid = fake_world()
      put_wm(pid, "server5", %{uid: nil, pending: 0})
      put_bases(pid, %{@t4.base_dataset => ms_ago(60_000)})

      assert {:ok, %{started: true, forced: true}} =
               MeiliReplication.transport_once(fake_rpc(pid))
    end

    test "an unreadable target watermark with fresh bases stays :unknown, NEVER starts a cycle" do
      # e.g. a host mid-activation restart: its base is fine, nothing is owed.
      configure([])
      pid = fake_world()
      put_wm(pid, "server5", %{uid: nil, pending: 0})
      put_fresh_bases(pid)

      rpc = guard_no_start(pid, "target watermark unreadable, bases fresh")
      assert MeiliReplication.transport_once(rpc) == {:ok, :unknown}
    end

    test "build advanced but Meili busy + bases FRESH → :busy, NEVER starts a cycle" do
      configure([])
      pid = fake_world()
      put_wm(pid, "server6", %{uid: 100, pending: 5})
      put_fresh_bases(pid)

      rpc = guard_no_start(pid, "busy with fresh bases")
      assert MeiliReplication.transport_once(rpc) == {:ok, :busy}
      assert Agent.get(pid, & &1.started) == nil
    end
  end

  describe "B-454 staleness force-ship (busy must defer, not starve)" do
    test "busy + a base older than the budget → forces a cycle" do
      configure(transport_max_staleness_ms: to_timeout(hour: 2))
      pid = fake_world()
      put_wm(pid, "server6", %{uid: 100, pending: 5})
      # server4 shipped 3h ago, server5 is fresh → the OLDEST base drives the force.
      put_bases(pid, %{
        @t4.base_dataset => ms_ago(to_timeout(hour: 3)),
        @t5.base_dataset => ms_ago(60_000)
      })

      assert {:ok, %{started: true, forced: true}} =
               MeiliReplication.transport_once(fake_rpc(pid))

      assert Agent.get(pid, & &1.started)
    end

    test "busy + a target that NEVER received → forces (its first full send is owed)" do
      configure(transport_max_staleness_ms: to_timeout(hour: 2))
      pid = fake_world()
      put_wm(pid, "server6", %{uid: 100, pending: 5})
      put_bases(pid, %{@t4.base_dataset => ms_ago(60_000)})

      assert {:ok, %{started: true, forced: true}} =
               MeiliReplication.transport_once(fake_rpc(pid))
    end

    test "busy + a base READ FAILURE → stays :busy (never force on incomplete information)" do
      configure(transport_max_staleness_ms: to_timeout(hour: 2))
      pid = fake_world()
      put_wm(pid, "server6", %{uid: 100, pending: 5})

      put_bases(pid, %{
        @t4.base_dataset => ms_ago(to_timeout(hour: 9)),
        @t5.base_dataset => ms_ago(60_000)
      })

      Agent.update(pid, fn st -> %{st | read_fail: MapSet.new([@t4.base_dataset])} end)

      rpc = guard_no_start(pid, "base read failed")
      assert MeiliReplication.transport_once(rpc) == {:ok, :busy}
    end

    test "busy + stale but the last cycle FAILED recently → held on cooldown" do
      configure(
        transport_max_staleness_ms: to_timeout(hour: 2),
        transport_force_cooldown_ms: to_timeout(minute: 30)
      )

      pid = fake_world()
      put_wm(pid, "server6", %{uid: 100, pending: 5})

      put_bases(pid, %{
        @t4.base_dataset => ms_ago(to_timeout(hour: 3)),
        @t5.base_dataset => ms_ago(to_timeout(hour: 3))
      })

      Agent.update(pid, fn st ->
        %{
          st
          | transport_result: {:error, {:quiesce_failed, :timeout}},
            transport_started_at: System.system_time(:second) - 120
        }
      end)

      rpc = guard_no_start(pid, "recent failed cycle (cooldown)")
      assert MeiliReplication.transport_once(rpc) == {:ok, {:busy, :force_cooldown}}
    end

    test "busy + stale + the failure is OLDER than the cooldown → forces again" do
      configure(
        transport_max_staleness_ms: to_timeout(hour: 2),
        transport_force_cooldown_ms: to_timeout(minute: 30)
      )

      pid = fake_world()
      put_wm(pid, "server6", %{uid: 100, pending: 5})

      put_bases(pid, %{
        @t4.base_dataset => ms_ago(to_timeout(hour: 3)),
        @t5.base_dataset => ms_ago(to_timeout(hour: 3))
      })

      Agent.update(pid, fn st ->
        %{
          st
          | transport_result: {:error, {:quiesce_failed, :timeout}},
            transport_started_at: System.system_time(:second) - 3_600
        }
      end)

      assert {:ok, %{started: true, forced: true}} =
               MeiliReplication.transport_once(fake_rpc(pid))
    end

    test "busy + stale but a per-target send error in the last {:ok, _} cycle → held (B-453 partial-failure shape)" do
      configure(
        transport_max_staleness_ms: to_timeout(hour: 2),
        transport_force_cooldown_ms: to_timeout(minute: 30)
      )

      pid = fake_world()
      put_wm(pid, "server6", %{uid: 100, pending: 5})

      put_bases(pid, %{
        @t4.base_dataset => ms_ago(to_timeout(hour: 3)),
        @t5.base_dataset => ms_ago(to_timeout(hour: 3))
      })

      Agent.update(pid, fn st ->
        %{
          st
          | transport_result: {:ok, %{hwm: "x", targets: [{"server4", {:error, :ssh}}, {"server5", :ok}]}},
            transport_started_at: System.system_time(:second) - 120
        }
      end)

      rpc = guard_no_start(pid, "recent partial send failure (cooldown)")
      assert MeiliReplication.transport_once(rpc) == {:ok, {:busy, :force_cooldown}}
    end
  end

  describe "B-454 option 1: forced ship → LIVE snapshot (never quiesce a busy builder)" do
    test "a NORMAL idle :ship quiesces (live_snapshot: false)" do
      configure([])
      pid = fake_world()
      # default fake: server6 uid 100 > serving, pending 0 → a clean :ship.
      assert {:ok, %{started: true, forced: false, live: false}} =
               MeiliReplication.transport_once(fake_rpc(pid))

      assert Keyword.fetch!(Agent.get(pid, & &1.started_opts), :live_snapshot) == false
    end

    test "a FORCED ship (busy + stale base) asks the build box for a live snapshot" do
      configure(transport_max_staleness_ms: to_timeout(hour: 2))
      pid = fake_world()
      put_wm(pid, "server6", %{uid: 100, pending: 5})

      put_bases(pid, %{
        @t4.base_dataset => ms_ago(to_timeout(hour: 3)),
        @t5.base_dataset => ms_ago(to_timeout(hour: 3))
      })

      assert {:ok, %{started: true, forced: true, live: true}} =
               MeiliReplication.transport_once(fake_rpc(pid))

      assert Keyword.fetch!(Agent.get(pid, & &1.started_opts), :live_snapshot) == true
    end

    test "the live-snapshot knob off → a forced ship reverts to quiesce (live_snapshot: false)" do
      configure(
        transport_max_staleness_ms: to_timeout(hour: 2),
        transport_force_live_snapshot: false
      )

      pid = fake_world()
      put_wm(pid, "server6", %{uid: 100, pending: 5})

      put_bases(pid, %{
        @t4.base_dataset => ms_ago(to_timeout(hour: 3)),
        @t5.base_dataset => ms_ago(to_timeout(hour: 3))
      })

      assert {:ok, %{started: true, forced: true, live: false}} =
               MeiliReplication.transport_once(fake_rpc(pid))

      assert Keyword.fetch!(Agent.get(pid, & &1.started_opts), :live_snapshot) == false
    end
  end

  describe "B-460 :no_change staleness force-ship (inverted uids must not starve)" do
    # The incident shape: the serving hosts' local api-tail writes pushed
    # their task uids PAST the builder's, so the uid gate read "caught up"
    # forever while the builder sat millions of docs ahead (2026-07-05:
    # build 255_772 vs serving 261_902/259_623).
    test "serving uids past the builder + a stale base → forces a cycle" do
      configure(transport_max_staleness_ms: to_timeout(hour: 2))
      pid = fake_world()
      put_wm(pid, "server6", %{uid: 255_772, pending: 2})
      put_wm(pid, "server4", %{uid: 261_902, pending: 0})
      put_wm(pid, "server5", %{uid: 259_623, pending: 0})

      put_bases(pid, %{
        @t4.base_dataset => ms_ago(to_timeout(hour: 20)),
        @t5.base_dataset => ms_ago(to_timeout(hour: 20))
      })

      assert {:ok, %{started: true, forced: true}} =
               MeiliReplication.transport_once(fake_rpc(pid))

      assert Agent.get(pid, & &1.started)
    end

    test "serving uids past the builder + FRESH bases → :no_change, no cycle" do
      configure(transport_max_staleness_ms: to_timeout(hour: 2))
      pid = fake_world()
      put_wm(pid, "server6", %{uid: 100, pending: 0})
      put_wm(pid, "server4", %{uid: 500, pending: 0})
      put_wm(pid, "server5", %{uid: 400, pending: 0})
      put_fresh_bases(pid)

      rpc = guard_no_start(pid, "no_change with fresh bases")
      assert MeiliReplication.transport_once(rpc) == {:ok, :no_change}
    end

    test ":no_change + stale + a base READ FAILURE → stays :no_change (no blind force)" do
      configure(transport_max_staleness_ms: to_timeout(hour: 2))
      pid = fake_world()
      for s <- ["server6", "server4", "server5"], do: put_wm(pid, s, %{uid: 7, pending: 0})

      put_bases(pid, %{
        @t4.base_dataset => ms_ago(to_timeout(hour: 9)),
        @t5.base_dataset => ms_ago(60_000)
      })

      Agent.update(pid, fn st -> %{st | read_fail: MapSet.new([@t4.base_dataset])} end)

      rpc = guard_no_start(pid, "no_change with a failed base read")
      assert MeiliReplication.transport_once(rpc) == {:ok, :no_change}
    end

    test ":no_change + stale but the last cycle FAILED recently → held on cooldown" do
      configure(
        transport_max_staleness_ms: to_timeout(hour: 2),
        transport_force_cooldown_ms: to_timeout(minute: 30)
      )

      pid = fake_world()
      for s <- ["server6", "server4", "server5"], do: put_wm(pid, s, %{uid: 7, pending: 0})

      put_bases(pid, %{
        @t4.base_dataset => ms_ago(to_timeout(hour: 3)),
        @t5.base_dataset => ms_ago(to_timeout(hour: 3))
      })

      Agent.update(pid, fn st ->
        %{
          st
          | transport_result: {:error, {:quiesce_failed, {:quiesce_timeout, :builds_in_flight}}},
            transport_started_at: System.system_time(:second) - 120
        }
      end)

      rpc = guard_no_start(pid, "recent failed cycle (cooldown)")
      assert MeiliReplication.transport_once(rpc) == {:ok, {:no_change, :force_cooldown}}
    end

    test "caught up but a target NEVER received → forces (its first full send is owed)" do
      configure(transport_max_staleness_ms: to_timeout(hour: 2))
      pid = fake_world()
      for s <- ["server6", "server4", "server5"], do: put_wm(pid, s, %{uid: 7, pending: 0})
      # only @t4 has a base; @t5 never received anything
      put_bases(pid, %{@t4.base_dataset => ms_ago(60_000)})

      assert {:ok, %{started: true, forced: true}} =
               MeiliReplication.transport_once(fake_rpc(pid))
    end
  end

  describe "B-454 stale_decision/3 (pure staleness override)" do
    @budget to_timeout(hour: 2)

    test ":fresh when every base is within budget" do
      now = System.system_time(:millisecond)

      assert MeiliReplication.stale_decision(
               [{:ok, Integer.to_string(now - 60_000)}, {:ok, Integer.to_string(now)}],
               now,
               @budget
             ) == :fresh
    end

    test ":force when the oldest base exceeds the budget" do
      now = System.system_time(:millisecond)

      assert MeiliReplication.stale_decision(
               [{:ok, Integer.to_string(now - @budget - 1)}, {:ok, Integer.to_string(now)}],
               now,
               @budget
             ) == :force
    end

    test ":force on a never-received target (nil base)" do
      now = System.system_time(:millisecond)

      assert MeiliReplication.stale_decision(
               [{:ok, nil}, {:ok, Integer.to_string(now)}],
               now,
               @budget
             ) == :force
    end

    test ":force on a non-numeric legacy hwm (predates ms-epoch naming = ancient)" do
      now = System.system_time(:millisecond)
      assert MeiliReplication.stale_decision([{:ok, "cutover-20260619"}], now, @budget) == :force
    end

    test ":unknown on any read failure or an empty read set" do
      now = System.system_time(:millisecond)
      assert MeiliReplication.stale_decision([:error, {:ok, nil}], now, @budget) == :unknown
      assert MeiliReplication.stale_decision([], now, @budget) == :unknown
    end
  end

  describe "last_ship_results/1 (B-453 per-host ship-failure feed)" do
    # Minimal status stub — returns whatever `result` the test wants for the
    # `meili_transport_status` call; any other RPC is unexpected here.
    defp status_rpc(result) do
      fn "server6", :meili_transport_status, [], _t -> %{phase: :idle, result: result} end
    end

    test ":unknown when transport is disabled (no RPC made)" do
      configure(transport_enabled: false)
      rpc = fn _, _, _, _ -> flunk("must not RPC while transport disabled") end
      assert MeiliReplication.last_ship_results(rpc) == :unknown
    end

    test "normalizes the last cycle's per-host targets" do
      configure([])

      result =
        {:ok,
         %{
           hwm: "1783146160304",
           targets: [
             {"server4", {:error, {:missing_snapshot, "hot/meili@from"}}},
             {"server5", :ok}
           ]
         }}

      assert [
               %{server: "server4", ok?: false, error: {:error, {:missing_snapshot, _}}},
               %{server: "server5", ok?: true, error: nil}
             ] = MeiliReplication.last_ship_results(status_rpc(result))
    end

    test "treats a `{:ok, _}` send envelope as success" do
      configure([])
      result = {:ok, %{targets: [{"server4", {:ok, :sent}}]}}

      assert [%{server: "server4", ok?: true}] =
               MeiliReplication.last_ship_results(status_rpc(result))
    end

    test ":unknown when no cycle has run yet (result nil)" do
      configure([])
      assert MeiliReplication.last_ship_results(status_rpc(nil)) == :unknown
    end

    test ":unknown on a whole-cycle failure (quiesce/snapshot — no per-host send ran)" do
      configure([])
      result = {:error, {:quiesce_failed, :timeout}}
      assert MeiliReplication.last_ship_results(status_rpc(result)) == :unknown
    end

    test ":unknown when the build box is unreachable (RPC raises/badrpc)" do
      configure([])

      assert MeiliReplication.last_ship_results(fn _, _, _, _ -> {:badrpc, :nodedown} end) ==
               :unknown
    end
  end

  defp ms_ago(delta_ms), do: Integer.to_string(System.system_time(:millisecond) - delta_ms)

  defp put_bases(pid, bases), do: Agent.update(pid, fn st -> %{st | bases: bases} end)

  defp put_fresh_bases(pid) do
    put_bases(pid, %{@t4.base_dataset => ms_ago(60_000), @t5.base_dataset => ms_ago(60_000)})
  end

  # A fake rpc that flunks if the controller tries to START a transport cycle.
  defp guard_no_start(pid, why) do
    fn server, fun, args, t ->
      if fun == :meili_transport_start, do: flunk("must not start a cycle when #{why}")
      fake_rpc(pid).(server, fun, args, t)
    end
  end
end

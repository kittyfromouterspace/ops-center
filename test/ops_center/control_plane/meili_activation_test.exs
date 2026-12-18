defmodule OpsCenter.ControlPlane.MeiliActivationTest do
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.MeiliActivation

  defp host(server, opts) do
    %{
      server: server,
      received_hwm: opts[:received],
      activated_hwm: opts[:activated],
      in_pool: Keyword.get(opts, :in_pool, true),
      ready: Keyword.get(opts, :ready, true)
    }
  end

  describe "next_action/2 — single steps" do
    test "nil target → converged (nothing to activate)" do
      hosts = [host("server4", received: nil, activated: nil)]
      assert MeiliActivation.next_action(hosts, nil) == :converged
    end

    test "all hosts already serving target → converged" do
      hosts = [
        host("server4", received: "h2", activated: "h2"),
        host("server5", received: "h2", activated: "h2")
      ]

      assert MeiliActivation.next_action(hosts, "h2") == :converged
    end

    test "a host that received target but doesn't serve it is gated out first (peer serving)" do
      hosts = [
        host("server4", received: "h2", activated: "h1"),
        host("server5", received: "h2", activated: "h2")
      ]

      assert MeiliActivation.next_action(hosts, "h2") == {:gate_out, "server4"}
    end

    test "equal lag → deterministic tiebreak on lowest server name" do
      # Both equally behind (activated h1) → server name breaks the tie.
      hosts = [
        host("server5", received: "h2", activated: "h1"),
        host("server4", received: "h2", activated: "h1")
      ]

      assert MeiliActivation.next_action(hosts, "h2") == {:gate_out, "server4"}
    end

    test "most-behind host rolls first even if it sorts later by name" do
      # server4 is only one set behind (h8), server5 is many behind (h1). server5
      # must be picked despite its higher name — otherwise a continuously-advancing
      # target lets server4 monopolise activation and server5 starves.
      hosts = [
        host("server4", received: "h9", activated: "h8"),
        host("server5", received: "h9", activated: "h1")
      ]

      assert MeiliActivation.next_action(hosts, "h9") == {:gate_out, "server5"}
    end

    test "a never-activated host (nil) is maximally behind → rolls before one that has activated" do
      hosts = [
        host("server4", received: "h2", activated: "h1"),
        host("server5", received: "h2", activated: nil)
      ]

      assert MeiliActivation.next_action(hosts, "h2") == {:gate_out, "server5"}
    end

    test "out-of-pool host not yet activated → activate it" do
      hosts = [
        host("server4", received: "h2", activated: "h1", in_pool: false, ready: false),
        host("server5", received: "h2", activated: "h2")
      ]

      assert MeiliActivation.next_action(hosts, "h2") == {:activate, "server4"}
    end

    test "out-of-pool host activated but not ready → verify" do
      hosts = [
        host("server4", received: "h2", activated: "h2", in_pool: false, ready: false),
        host("server5", received: "h2", activated: "h2")
      ]

      assert MeiliActivation.next_action(hosts, "h2") == {:verify, "server4"}
    end

    test "out-of-pool host activated + ready → return to pool" do
      hosts = [
        host("server4", received: "h2", activated: "h2", in_pool: false, ready: true),
        host("server5", received: "h2", activated: "h2")
      ]

      assert MeiliActivation.next_action(hosts, "h2") == {:return, "server4"}
    end

    test "the out-of-pool host is driven to completion before any peer is touched" do
      # server4 is mid-roll (out, not yet activated); server5 ALSO needs activation
      # but must wait — only one host out at a time.
      hosts = [
        host("server4", received: "h2", activated: "h1", in_pool: false, ready: false),
        host("server5", received: "h2", activated: "h1", in_pool: true)
      ]

      assert MeiliActivation.next_action(hosts, "h2") == {:activate, "server4"}
    end
  end

  describe "next_action/3 — B-307 activation-lag threshold (hysteresis)" do
    test "a host within the threshold stays in-pool (:converged), not rolled" do
      # server4 serves an index 3 hwm-units behind target. A threshold of 5
      # tolerates that (converged); the zero-threshold form gates it out to re-clone.
      hosts = [
        host("server4", received: "100", activated: "97", in_pool: true, ready: true),
        host("server5", received: "100", activated: "100", in_pool: true, ready: true)
      ]

      assert MeiliActivation.next_action(hosts, "100", 5) == :converged
      assert MeiliActivation.next_action(hosts, "100", 0) == {:gate_out, "server4"}
    end

    test "lag exactly at the threshold is within tolerance (strict >, so not rolled)" do
      hosts = [
        host("server4", received: "100", activated: "95", in_pool: true, ready: true),
        host("server5", received: "100", activated: "100", in_pool: true, ready: true)
      ]

      assert MeiliActivation.next_action(hosts, "100", 5) == :converged
    end

    test "a host that drifts more than the threshold behind is rolled" do
      hosts = [
        host("server4", received: "100", activated: "90", in_pool: true, ready: true),
        host("server5", received: "100", activated: "100", in_pool: true, ready: true)
      ]

      assert MeiliActivation.next_action(hosts, "100", 5) == {:gate_out, "server4"}
    end

    test "a never-activated host is maximally behind regardless of threshold" do
      hosts = [
        host("server4", received: "100", activated: nil, in_pool: true, ready: true),
        host("server5", received: "100", activated: "100", in_pool: true, ready: true)
      ]

      assert MeiliActivation.next_action(hosts, "100", 999) == {:gate_out, "server4"}
    end

    test "an out-of-pool host returns promptly instead of chasing a target that ticked up < threshold" do
      # server4 is out, just activated its own received "098"; the global target has
      # since advanced to "100" (2 units, < threshold 5). It RETURNS serving "098"
      # rather than re-activating to chase "100" (the pre-B-307 mid-roll chase).
      hosts = [
        host("server4", received: "098", activated: "098", in_pool: false, ready: true),
        host("server5", received: "100", activated: "100", in_pool: true, ready: true)
      ]

      assert MeiliActivation.next_action(hosts, "100", 5) == {:return, "server4"}
    end

    test "within-threshold activation lag is :converged, not a false awaiting_transport (received == target)" do
      # Both received target; server4 is 2 behind on ACTIVATION but within threshold.
      # Must be :converged — not surfaced as awaiting_transport (which is receive lag).
      hosts = [
        host("server4", received: "100", activated: "098", in_pool: true, ready: true),
        host("server5", received: "100", activated: "100", in_pool: true, ready: true)
      ]

      assert MeiliActivation.next_action(hosts, "100", 5) == :converged
    end
  end

  describe "next_action/4 — B-1959 wall-clock age of the served set" do
    # Both hosts received "1003"; server4 still serves "1000", 3 units behind,
    # within a threshold of 5. By hwm difference alone that is :converged forever.
    defp age_hosts(s4_activated \\ "1000", s4_in_pool \\ true) do
      [
        host("server4",
          received: "1003",
          activated: s4_activated,
          in_pool: s4_in_pool,
          ready: true
        ),
        host("server5", received: "1003", activated: "1003", in_pool: true, ready: true)
      ]
    end

    test "a served set younger than the threshold by the clock stays in-pool" do
      assert MeiliActivation.next_action(age_hosts(), "1003", 5, 1004) == :converged
    end

    test "a served set older than the threshold by the clock rolls, even when the hwm lag is within it" do
      assert MeiliActivation.next_action(age_hosts(), "1003", 5, 1006) == {:gate_out, "server4"}
    end

    test "a refused receive cannot freeze a host below the threshold (the deadlock this exists for)" do
      # Transport is refused for space, so received stays at "1003" however long
      # the clock runs. Without the age criterion server4 serves "1000" forever
      # and the base it pins keeps every later receive refused.
      assert MeiliActivation.next_action(age_hosts(), "1003", 5, 1_000_000) ==
               {:gate_out, "server4"}

      assert MeiliActivation.next_action(age_hosts(), "1003", 5) == :converged
    end

    test "a refused host rolls onto what it HAS when the peer holds a newer target" do
      # The live 2026-10-13 shape: server4 keeps receiving, so the fleet target
      # ("1009") is a set server5 can never receive while its old clone origin
      # pins the space the refusal is about. Keying on received == target left
      # server5 :awaiting_transport forever.
      hosts = [
        host("server4", received: "1009", activated: "1009", in_pool: true, ready: true),
        host("server5", received: "1003", activated: "1000", in_pool: true, ready: true)
      ]

      assert MeiliActivation.next_action(hosts, "1009", 10, 1_000_000) == {:gate_out, "server5"}

      out = List.replace_at(hosts, 1, %{Enum.at(hosts, 1) | in_pool: false})
      assert MeiliActivation.next_action(out, "1009", 10, 1_000_000) == {:activate, "server5"}

      # Without a clock (next_action/3) the old exact-target behaviour holds.
      assert MeiliActivation.next_action(hosts, "1009", 10) ==
               {:wait, {:awaiting_transport, "server5"}}
    end

    test "a refused host already serving everything it received waits on transport" do
      hosts = [
        host("server4", received: "1009", activated: "1009", in_pool: true, ready: true),
        host("server5", received: "1003", activated: "1003", in_pool: true, ready: true)
      ]

      assert MeiliActivation.next_action(hosts, "1009", 10, 1_000_000) ==
               {:wait, {:awaiting_transport, "server5"}}
    end

    test "a host gated out for age is activated, not returned unactivated" do
      # Guard against a gate_out/return loop: drive_out must use the same
      # staleness the gate-out decision used.
      assert MeiliActivation.next_action(age_hosts("1000", false), "1003", 5, 1010) ==
               {:activate, "server4"}

      assert MeiliActivation.next_action(age_hosts("1003", false), "1003", 5, 1010) ==
               {:return, "server4"}
    end

    test "serving the newest received set never rolls, however old it is" do
      hosts = [
        host("server4", received: "1003", activated: "1003", in_pool: true, ready: true),
        host("server5", received: "1003", activated: "1003", in_pool: true, ready: true)
      ]

      assert MeiliActivation.next_action(hosts, "1003", 5, 9_999_999) == :converged
    end

    test "a nil clock is exactly next_action/3" do
      assert MeiliActivation.next_action(age_hosts(), "1003", 5, nil) ==
               MeiliActivation.next_action(age_hosts(), "1003", 5)
    end

    test "age_ms/2 is the clock age of an epoch-ms hwm; nil and legacy hwms are :infinity" do
      assert MeiliActivation.age_ms("1000", 1006) == 6
      assert MeiliActivation.age_ms("1000", 900) == 0
      assert MeiliActivation.age_ms(nil, 1006) == :infinity
      assert MeiliActivation.age_ms("meili-legacy", 1006) == :infinity
    end
  end

  describe "lag_ms/2 (hysteresis measure + per-roll telemetry)" do
    test "numeric hwms → epoch-ms difference, never negative" do
      assert MeiliActivation.lag_ms("100", "150") == 50
      assert MeiliActivation.lag_ms("100", "100") == 0
      assert MeiliActivation.lag_ms("150", "100") == 0
    end

    test "nil or non-numeric legacy hwm → :infinity (maximally stale)" do
      assert MeiliActivation.lag_ms(nil, "100") == :infinity
      assert MeiliActivation.lag_ms("cutover-2026", "100") == :infinity
    end
  end

  describe "zero-downtime guard" do
    test "won't gate out a host if no peer is serving" do
      # Single host needing activation, no peer in pool → must wait, never gate out
      # the last serving node.
      hosts = [host("server4", received: "h2", activated: "h1", in_pool: true)]
      assert MeiliActivation.next_action(hosts, "h2") == {:wait, :no_serving_peer}
    end

    test "a host needing activation whose peer is also down waits rather than rolling" do
      # server5 is out (down) and can't activate (hasn't received h2) → it gets
      # returned; server4 must NOT be gated out while server5 is out.
      hosts = [
        host("server4", received: "h2", activated: "h1", in_pool: true),
        host("server5", received: "h1", activated: "h1", in_pool: false, ready: true)
      ]

      # server5 is out → driven first; it can't activate h2 (not received) → return.
      assert MeiliActivation.next_action(hosts, "h2") == {:return, "server5"}
    end

    test "at_most_one_out? flags two simultaneous out-of-pool hosts" do
      hosts = [
        host("server4", received: "h2", activated: "h1", in_pool: false),
        host("server5", received: "h2", activated: "h1", in_pool: false)
      ]

      refute MeiliActivation.at_most_one_out?(hosts)

      assert MeiliActivation.at_most_one_out?([
               host("server4", received: "h2", activated: "h2", in_pool: false)
             ])
    end

    test "recover_over_committed returns ONE host (pool-in) when both are out — B-549" do
      hosts = [
        host("server4", received: "h2", activated: "h1", in_pool: false, ready: true),
        host("server5", received: "h2", activated: "h1", in_pool: false, ready: true)
      ]

      # recovery is a pool-in, never a restart (peer is also out)
      assert {:return, _server} = MeiliActivation.recover_over_committed(hosts)
    end

    test "recover_over_committed prefers the freshest live index among out hosts — B-549" do
      hosts = [
        host("server4", received: "h3", activated: "1783596123675", in_pool: false, ready: true),
        host("server5", received: "h3", activated: "1783603444776", in_pool: false, ready: true)
      ]

      # server5's live index is newer → return it first (best restores serving)
      assert MeiliActivation.recover_over_committed(hosts) == {:return, "server5"}
    end

    test "recover_over_committed prefers a ready host over a not-ready one — B-549" do
      hosts = [
        # server4 is fresher but its Meili isn't ready; server5 is ready → pick server5
        host("server4", received: "h2", activated: "9", in_pool: false, ready: false),
        host("server5", received: "h2", activated: "1", in_pool: false, ready: true)
      ]

      assert MeiliActivation.recover_over_committed(hosts) == {:return, "server5"}
    end

    test "recover_over_committed waits if (racily) nothing is actually out — B-549" do
      hosts = [
        host("server4", received: "h2", activated: "h2", in_pool: true),
        host("server5", received: "h2", activated: "h2", in_pool: true)
      ]

      assert MeiliActivation.recover_over_committed(hosts) == {:wait, :none_out}
    end

    test "a host that hasn't received target is never activated (waits for transport)" do
      hosts = [
        host("server4", received: "h1", activated: "h1", in_pool: true),
        host("server5", received: "h1", activated: "h1", in_pool: true)
      ]

      # Neither host has received h2 yet → nothing to *activate*, but the fleet is
      # NOT serving h2, so this is a transport wait, not convergence (B-452). It
      # must never report :converged while a host is behind — that masked server4
      # sitting ~4 days behind (2026-07-02).
      assert MeiliActivation.next_action(hosts, "h2") == {:wait, {:awaiting_transport, "server4"}}
    end

    test "one host serving target, the other behind on transport → awaiting_transport, not converged (B-452)" do
      # The exact incident shape: server5 serves the target, server4 never
      # received it. Previously most_behind found nothing to activate and the
      # branch collapsed to :converged, hiding server4's lag from /drift + logs.
      hosts = [
        host("server4", received: "h1", activated: "h1", in_pool: true),
        host("server5", received: "h2", activated: "h2", in_pool: true)
      ]

      assert MeiliActivation.next_action(hosts, "h2") == {:wait, {:awaiting_transport, "server4"}}
    end
  end

  # Drive the sequencer through a full activation of both hosts, applying each
  # primitive's effect to a model world, asserting the zero-downtime invariant at
  # EVERY step: at most one host out, and always at least one host serving.
  describe "full-roll simulation (zero-downtime acceptance)" do
    defp apply_action({:gate_out, s}, world, _t), do: put_in(world[s].in_pool, false)

    defp apply_action({:activate, s}, world, t) do
      world |> put_in([s, :activated_hwm], t) |> put_in([s, :ready], false)
    end

    defp apply_action({:verify, s}, world, _t), do: put_in(world[s].ready, true)
    defp apply_action({:return, s}, world, _t), do: put_in(world[s].in_pool, true)

    defp world_to_hosts(world), do: Map.values(world)

    defp run_roll(world, target, max_steps \\ 50) do
      Enum.reduce_while(1..max_steps, world, fn _, world ->
        hosts = world_to_hosts(world)

        # invariants hold BEFORE every decision
        assert MeiliActivation.at_most_one_out?(hosts), "two hosts out of pool: #{inspect(hosts)}"
        assert Enum.any?(hosts, & &1.in_pool), "no host serving: #{inspect(hosts)}"

        case MeiliActivation.next_action(hosts, target) do
          :converged -> {:halt, world}
          {:wait, reason} -> {:halt, {:wait, reason}}
          action -> {:cont, apply_action(action, world, target)}
        end
      end)
    end

    test "both hosts roll from h1 to h2 with no outage, ending served + in pool" do
      world = %{
        "server4" => host("server4", received: "h2", activated: "h1", in_pool: true, ready: true),
        "server5" => host("server5", received: "h2", activated: "h1", in_pool: true, ready: true)
      }

      result = run_roll(world, "h2")

      refute match?({:wait, _}, result), "roll stalled: #{inspect(result)}"

      for {_s, h} <- result do
        assert h.activated_hwm == "h2"
        assert h.in_pool
      end
    end

    # The production scenario (B-306/B-307): transport keeps BOTH recv-bases current
    # and the build hwm advances by one each time a roll completes / the fleet
    # converges (fresh index work keeps landing). Real hwms are fixed-width (13-digit
    # epoch-ms), so lexicographic == numeric; zero-pad so the model matches.
    defp advance_sim(threshold, ticks) do
      hwm = fn n -> n |> Integer.to_string() |> String.pad_leading(6, "0") end

      initial = %{
        "server4" => host("server4", received: hwm.(1), activated: hwm.(1), in_pool: true, ready: true),
        "server5" => host("server5", received: hwm.(1), activated: hwm.(1), in_pool: true, ready: true)
      }

      Enum.reduce(1..ticks, {%{"server4" => 0, "server5" => 0}, 0, initial, 1}, fn _, {rolls, converged, world, target} ->
        t = hwm.(target)
        world = Map.new(world, fn {s, h} -> {s, %{h | received_hwm: t}} end)
        hosts = Map.values(world)

        # zero-downtime invariants must hold at EVERY tick, regardless of threshold.
        assert MeiliActivation.at_most_one_out?(hosts)
        assert Enum.any?(hosts, & &1.in_pool)

        case MeiliActivation.next_action(hosts, t, threshold) do
          {:gate_out, s} ->
            {rolls, converged, put_in(world[s].in_pool, false), target}

          {:activate, s} ->
            {Map.update!(rolls, s, &(&1 + 1)), converged,
             world |> put_in([s, :activated_hwm], t) |> put_in([s, :ready], false), target}

          {:verify, s} ->
            {rolls, converged, put_in(world[s].ready, true), target}

          {:return, s} ->
            {rolls, converged, put_in(world[s].in_pool, true), target + 1}

          :converged ->
            {rolls, converged + 1, world, target + 1}

          {:wait, _} ->
            {rolls, converged, world, target}
        end
      end)
    end

    test "most-behind keeps the two hosts balanced under a continuously-advancing target (B-306)" do
      # With first-by-name selection server4 monopolises every roll and server5
      # starves (observed 594× vs 23×). Most-behind must alternate them.
      {rolls, _converged, _world, _target} = advance_sim(0, 200)
      assert rolls["server4"] > 10 and rolls["server5"] > 10, "a host starved: #{inspect(rolls)}"
      assert abs(rolls["server4"] - rolls["server5"]) <= 2, "unbalanced: #{inspect(rolls)}"
    end

    test "B-307: a hysteresis threshold bounds re-clones under a continuously-advancing target" do
      # Exact-equality (threshold 0) re-clones on essentially every tick — the
      # pre-B-307 thrash. A threshold lets a host stay in-pool until it drifts
      # past it, so the fleet rests at :converged between rolls and each host is
      # re-cloned far less often, while most-behind still keeps them balanced.
      {thrash, thrash_converged, _, _} = advance_sim(0, 300)
      {rolls, converged, _, _} = advance_sim(5, 300)

      assert converged > thrash_converged,
             "hysteresis should rest at :converged more (#{converged} vs #{thrash_converged})"

      assert rolls["server4"] + rolls["server5"] < thrash["server4"] + thrash["server5"],
             "hysteresis should re-clone less: #{inspect(rolls)} vs #{inspect(thrash)}"

      assert converged > 0
      assert abs(rolls["server4"] - rolls["server5"]) <= 2, "unbalanced: #{inspect(rolls)}"
    end

    test "roll completes the ready host, then surfaces the transport-lagged peer (B-452)" do
      # server5 hasn't received h2 yet → server4 rolls to h2 with no outage; then
      # the sequencer HALTS on server5's transport gap as {:wait, awaiting_transport}
      # rather than masquerading as :converged. That surfacing is the whole point —
      # server4 sat ~4 days behind (2026-07-02) precisely because this reported
      # :converged. The zero-downtime invariants are asserted inside run_roll.
      world = %{
        "server4" => host("server4", received: "h2", activated: "h1", in_pool: true, ready: true),
        "server5" => host("server5", received: "h1", activated: "h1", in_pool: true, ready: true)
      }

      assert run_roll(world, "h2") == {:wait, {:awaiting_transport, "server5"}}

      # And the resulting steady state (server4 on h2, server5 still on h1, both in
      # pool) reports that same wait every tick — never :converged.
      steady = %{
        "server4" => host("server4", received: "h2", activated: "h2", in_pool: true, ready: true),
        "server5" => host("server5", received: "h1", activated: "h1", in_pool: true, ready: true)
      }

      assert MeiliActivation.next_action(world_to_hosts(steady), "h2") ==
               {:wait, {:awaiting_transport, "server5"}}
    end
  end
end

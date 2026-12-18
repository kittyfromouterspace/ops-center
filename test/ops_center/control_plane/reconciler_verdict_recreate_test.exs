defmodule OpsCenter.ControlPlane.ReconcilerVerdictRecreateTest do
  # async: false — toggles the global :verdict_recreate_detection application env.
  use ExUnit.Case, async: false

  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.ControlPlane.Reconciler.Actuator
  alias OpsCenter.ControlPlane.Reconciler.Decision

  setup do
    on_exit(fn ->
      Application.delete_env(:ops_center, :verdict_recreate_detection)
      Application.delete_env(:ops_center, :verdict_recreate_mode)
      Application.delete_env(:ops_center, :reconciler_mode)
    end)

    :ok
  end

  defp intent do
    %{
      desired_version: "art-v1",
      desired_config_hash: "cfg-v1",
      replica_servers: ["server1"],
      paused: false,
      health_check_grace_seconds: nil,
      deploy_coalesce_seconds: nil,
      desired_version_set_at: nil,
      max_swap_interval_seconds: nil
    }
  end

  # A version+config+health converged replica, pump + app clock FRESH (so it is
  # NOT app-dead / unconfirmed) — i.e. beating fine. app_status/liveness carry the
  # in-VM verdict; last_apply_attempted_at drives the boot-grace.
  defp replica(opts) do
    %{
      observed_version: "art-v1",
      observed_config_hash: "cfg-v1",
      health: :ok,
      swap_phase: :idle,
      swap_target_version: nil,
      swap_old_version: nil,
      last_swap_error: nil,
      last_swap_phase_at: nil,
      last_heartbeat_at: DateTime.utc_now(),
      app_last_heartbeat_at: DateTime.utc_now(),
      last_apply_attempted_at: opts[:last_apply_attempted_at],
      app_status: opts[:app_status],
      liveness: opts[:liveness],
      drain_safe: nil
    }
  end

  # B-746: default is now ABOVE @verdict_stall_condemn_seconds (900). It used to
  # be 300, which the soak showed is normal indexer load rather than a wedge —
  # every 3-minute stall observed in production recovered on its own.
  defp stalled(age \\ 1200), do: %{"db_ok" => true, "stalled" => true, "oldest_available_age_s" => age}

  defp producer_wedged, do: %{"db_ok" => true, "stalled" => false, "producers_ok" => false}

  defp evaluate(rep) do
    Reconciler.evaluate(%{
      server_name: "server1",
      intent: intent(),
      replica: rep,
      artifact: %{status: :ready},
      project: %{health_check_strategy: :heartbeat}
    })
  end

  describe "B-746 — a stall only condemns past the age threshold" do
    # Drawn from the 2026-07-27 soak of every :recreate_app_verdict emitted:
    # the 177-207s band self-resolved, the 1010-1130s band did not.
    test "a 3-minute stall (the 2026-07-27 band) does NOT condemn → :converged" do
      assert %Decision{decision: :converged} =
               evaluate(replica(app_status: "degraded", liveness: stalled(177)))
    end

    test "a 19-minute stall (the 2026-07-15 band) DOES condemn" do
      assert %Decision{decision: :recreate_app_verdict} =
               evaluate(replica(app_status: "degraded", liveness: stalled(1130)))
    end

    test "exactly at the threshold condemns (boundary is inclusive)" do
      assert %Decision{decision: :recreate_app_verdict} =
               evaluate(replica(app_status: "degraded", liveness: stalled(900)))
    end

    test "one second below the threshold does not" do
      assert %Decision{decision: :converged} =
               evaluate(replica(app_status: "degraded", liveness: stalled(899)))
    end

    test "a nil age fails CLOSED — stalled=true with no age must not condemn" do
      # An unnecessary recreate is destructive and evidence-losing (B-594); a
      # missed one is re-evaluated next tick. So missing data must not act.
      liveness = %{"db_ok" => true, "stalled" => true, "oldest_available_age_s" => nil}

      assert %Decision{decision: :converged} =
               evaluate(replica(app_status: "degraded", liveness: liveness))
    end

    test "an absent age key fails CLOSED too" do
      liveness = %{"db_ok" => true, "stalled" => true}

      assert %Decision{decision: :converged} =
               evaluate(replica(app_status: "degraded", liveness: liveness))
    end

    test "a numeric-string age is parsed rather than silently ignored" do
      liveness = %{"db_ok" => true, "stalled" => true, "oldest_available_age_s" => "1200"}

      assert %Decision{decision: :recreate_app_verdict} =
               evaluate(replica(app_status: "degraded", liveness: liveness))
    end

    test "the threshold is runtime-tunable without a deploy" do
      Application.put_env(:ops_center, :verdict_stall_condemn_seconds, 100)

      assert %Decision{decision: :recreate_app_verdict} =
               evaluate(replica(app_status: "degraded", liveness: stalled(177)))
    after
      Application.delete_env(:ops_center, :verdict_stall_condemn_seconds)
    end

    test "an unqueryable producer is NOT gated by the age threshold" do
      # Different failure mode, no duration attached — a producer that cannot be
      # queried is wedged regardless of how long any queue has been waiting.
      liveness = %{"db_ok" => true, "stalled" => false, "producers_ok" => false}

      assert %Decision{decision: :recreate_app_verdict} =
               evaluate(replica(app_status: "degraded", liveness: liveness))
    end

    test "the reason names the threshold so a decision explains itself" do
      assert %Decision{reason: reason} =
               evaluate(replica(app_status: "degraded", liveness: stalled(1130)))

      assert reason =~ "1130"
      assert reason =~ "condemn"
    end
  end

  describe "B-610 — verdict-driven recreate (observe-only)" do
    test "a stalled-indexer verdict with the DB up → :recreate_app_verdict" do
      assert %Decision{decision: :recreate_app_verdict} =
               evaluate(replica(app_status: "degraded", liveness: stalled()))
    end

    test "an unqueryable-producer verdict with the DB up → :recreate_app_verdict" do
      assert %Decision{decision: :recreate_app_verdict} =
               evaluate(replica(app_status: "degraded", liveness: producer_wedged()))
    end

    test "db_ok=false is NOT recreate-worthy (a VM restart can't fix a dead DB) → :converged" do
      # Age is deliberately 1200 (above the B-746 condemn threshold) so this
      # test still isolates db_ok. At the old 300 it would pass for the wrong
      # reason — the threshold, not the DB gate.
      liveness = %{"db_ok" => false, "stalled" => true, "oldest_available_age_s" => 1200}

      assert %Decision{decision: :converged} =
               evaluate(replica(app_status: "degraded", liveness: liveness))
    end

    test "a healthy verdict → :converged" do
      liveness = %{
        "db_ok" => true,
        "stalled" => false,
        "producers_ok" => true,
        "owned_backlog" => false
      }

      assert %Decision{decision: :converged} =
               evaluate(replica(app_status: "ok", liveness: liveness))
    end

    test "a nil app_status (node without the B-608 callback) → :converged (mixed-fleet fallback)" do
      assert %Decision{decision: :converged} = evaluate(replica(app_status: nil, liveness: nil))
    end

    test "boot-grace: a VM applied within the grace window is NOT condemned → :converged" do
      recent = DateTime.shift(DateTime.utc_now(), minute: -1)

      assert %Decision{decision: :converged} =
               evaluate(
                 replica(
                   app_status: "degraded",
                   liveness: stalled(),
                   last_apply_attempted_at: recent
                 )
               )
    end

    test "boot-grace elapsed (applied long ago) → :recreate_app_verdict" do
      old = DateTime.shift(DateTime.utc_now(), hour: -1)

      assert %Decision{decision: :recreate_app_verdict} =
               evaluate(
                 replica(
                   app_status: "degraded",
                   liveness: stalled(),
                   last_apply_attempted_at: old
                 )
               )
    end

    test "detection feature-gated off → :converged even with a wedge verdict" do
      Application.put_env(:ops_center, :verdict_recreate_detection, false)

      assert %Decision{decision: :converged} =
               evaluate(replica(app_status: "degraded", liveness: stalled()))
    end
  end

  describe "B-610 actuation gate (verdict_recreate_mode)" do
    test "defaults to :shadow — actuation inert even when global mode is authoritative" do
      assert Actuator.verdict_recreate_mode() == :shadow

      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      refute Actuator.verdict_recreate_authoritative?()
    end

    test "requires BOTH the global mode AND verdict_recreate_mode = :authoritative" do
      Application.put_env(:ops_center, :verdict_recreate_mode, :authoritative)
      Application.put_env(:ops_center, :reconciler_mode, :shadow)
      refute Actuator.verdict_recreate_authoritative?()

      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      assert Actuator.verdict_recreate_authoritative?()
    end
  end

  describe "B-654 actuation gate (app_dead_recreate_mode)" do
    setup do
      on_exit(fn -> Application.delete_env(:ops_center, :app_dead_recreate_mode) end)
      :ok
    end

    test "defaults to :authoritative — behavior unchanged (acts under the global authoritative mode)" do
      assert Actuator.app_dead_recreate_mode() == :authoritative

      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      assert Actuator.app_dead_recreate_authoritative?()
    end

    test "silenceable at runtime: app_dead_recreate_mode :shadow → inert even under global authoritative" do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.put_env(:ops_center, :app_dead_recreate_mode, :shadow)
      refute Actuator.app_dead_recreate_authoritative?()
    end
  end
end

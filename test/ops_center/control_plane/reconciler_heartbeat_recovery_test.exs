defmodule OpsCenter.ControlPlane.ReconcilerHeartbeatRecoveryTest do
  # async: false — these tests toggle the global :heartbeat_app_liveness_recovery
  # and :heartbeat_app_dead_seconds application env, so they must not run
  # concurrently with reconciler tests that assume the defaults.
  use ExUnit.Case, async: false

  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.ControlPlane.Reconciler.Decision

  setup do
    on_exit(fn ->
      Application.delete_env(:ops_center, :heartbeat_app_liveness_recovery)
      Application.delete_env(:ops_center, :heartbeat_app_dead_seconds)
      Application.delete_env(:ops_center, :heartbeat_recreate_requires_verdict)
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
      last_heartbeat_at: opts[:last_heartbeat_at] || DateTime.utc_now(),
      last_apply_attempted_at: nil,
      app_last_heartbeat_at: opts[:app_last_heartbeat_at],
      # B-654: the in-VM verdict fields. Default nil/empty → NOT a wedge (a busy
      # indexer that just went app-quiet). A test opts in to a real wedge via
      # `wedged: true`.
      app_status: if(opts[:wedged], do: "degraded", else: opts[:app_status]),
      liveness: if(opts[:wedged], do: %{"db_ok" => true, "stalled" => true}, else: opts[:liveness]),
      drain_safe: nil
    }
  end

  # A converged :heartbeat placement with a fresh pump and an app clock stale by
  # `app_stale_s` seconds. `wedged:` adds a real in-VM wedge verdict (B-654) — a
  # busy indexer (default) reports NO wedge.
  defp heartbeat_replica(app_stale_s, opts \\ []) do
    replica(
      Keyword.merge(
        [
          last_heartbeat_at: DateTime.utc_now(),
          app_last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -app_stale_s)
        ],
        opts
      )
    )
  end

  defp evaluate(rep, extra \\ %{}) do
    Reconciler.evaluate(
      Map.merge(
        %{
          server_name: "server1",
          intent: intent(),
          replica: rep,
          artifact: %{status: :ready},
          project: %{health_check_strategy: :heartbeat}
        },
        extra
      )
    )
  end

  describe "B-512 + B-654 — heartbeat placement app-liveness recovery" do
    test "clock-stale past 1200s AND a real wedge verdict → :recreate_app_dead" do
      assert %Decision{decision: :recreate_app_dead} =
               evaluate(heartbeat_replica(1300, wedged: true))
    end

    test "B-654: clock-stale past 1200s but NO wedge verdict (busy indexer) → :converged" do
      # The 2026-07-19 server6 bug: a busy indexer stops posting its in-VM heartbeat
      # during a long index/parse job (clock stale) while perfectly healthy
      # (app_status :ok, not stalled). Clock-silence alone must NOT recreate it.
      assert %Decision{decision: :converged} = evaluate(heartbeat_replica(1300))
    end

    test "app stale UNDER the long threshold, not wedged → :converged (busy indexer, B-474)" do
      assert %Decision{decision: :converged} = evaluate(heartbeat_replica(700))
    end

    test "B-746: this path is NOT gated by the verdict stall-age threshold" do
      # B-746 added a 900s condemn threshold to the B-610 verdict-recreate path.
      # It must NOT reach here. On this path the app clock is already stale past
      # 1200s and the wedge verdict is only corroboration that the replica is
      # genuinely wedged rather than a busy indexer — requiring another 900s of
      # queue age would quietly weaken the 2026-07-09 fix (ingest/build/parse
      # dead ~90 min because nothing recreated them).
      #
      # The `wedged:` fixture carries no `oldest_available_age_s` at all, which
      # the B-610 path deliberately fails closed on. Here it must still fire.
      assert %Decision{decision: :recreate_app_dead} =
               evaluate(heartbeat_replica(1300, wedged: true))

      # And an explicitly SHORT stall — below the B-610 threshold — still counts
      # as corroboration here.
      short_stall = %{"db_ok" => true, "stalled" => true, "oldest_available_age_s" => 60}

      assert %Decision{decision: :recreate_app_dead} =
               evaluate(
                 replica(
                   last_heartbeat_at: DateTime.utc_now(),
                   app_last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -1_300),
                   app_status: "degraded",
                   liveness: short_stall
                 )
               )
    end

    test "nil app clock (pump-only, never posted) stays :converged even past the threshold" do
      assert %Decision{decision: :converged} =
               evaluate(replica(app_last_heartbeat_at: nil, last_heartbeat_at: DateTime.utc_now()))
    end

    test "a STALE pump (node lost, not app crash) is not handled here as :recreate_app_dead" do
      # Both clocks stale → an earlier heartbeat/health branch owns it; the
      # app-dead recreate requires a FRESH pump (host proving the node is up).
      stale = DateTime.shift(DateTime.utc_now(), second: -1_300)

      refute match?(
               %Decision{decision: :recreate_app_dead},
               evaluate(replica(last_heartbeat_at: stale, app_last_heartbeat_at: stale, wedged: true))
             )
    end

    test "feature-gated off (heartbeat_app_liveness_recovery) → NOT :recreate_app_dead" do
      # With the app-dead recovery disabled, even a clock-stale + wedged placement is
      # never reaped via :recreate_app_dead. (It falls through to the observe-only
      # :recreate_app_verdict branch, which does not act.)
      Application.put_env(:ops_center, :heartbeat_app_liveness_recovery, false)

      refute match?(
               %Decision{decision: :recreate_app_dead},
               evaluate(heartbeat_replica(1300, wedged: true))
             )
    end

    test "B-654 escape hatch: heartbeat_recreate_requires_verdict=false → legacy clock-only recreate" do
      # Falls back to the pre-B-654 behavior: clock-silence alone recreates, no
      # verdict needed (for when the verdict signal is untrustworthy).
      Application.put_env(:ops_center, :heartbeat_recreate_requires_verdict, false)
      assert %Decision{decision: :recreate_app_dead} = evaluate(heartbeat_replica(1300))
    end

    test "threshold is runtime-tunable via :heartbeat_app_dead_seconds (with a wedge verdict)" do
      Application.put_env(:ops_center, :heartbeat_app_dead_seconds, 300)

      assert %Decision{decision: :recreate_app_dead} =
               evaluate(heartbeat_replica(700, wedged: true))
    end
  end

  describe "B-1546 — a KILLED app freezes its verdict; host CPU tells dead from busy" do
    test "clock stale past 1200s, frozen app_status ok, idle CPU → :recreate_app_dead" do
      # 2026-09-14: ingest/build/compute OOM-killed into a 401 boot loop, verdict
      # frozen at "ok", 0.04 cores for 11h. The B-654 gate alone never recreated them.
      assert %Decision{decision: :recreate_app_dead} =
               evaluate(heartbeat_replica(1300, app_status: "ok"), %{app_cpu_cores: 0.04})
    end

    test "busy indexer: ok verdict with CPU burning → :converged (B-654 preserved)" do
      assert %Decision{decision: :converged} =
               evaluate(heartbeat_replica(1300, app_status: "ok"), %{app_cpu_cores: 2.6})
    end

    test "no CPU evidence → :converged (fails closed to B-654)" do
      assert %Decision{decision: :converged} =
               evaluate(heartbeat_replica(1300, app_status: "ok"), %{app_cpu_cores: nil})

      assert %Decision{decision: :converged} = evaluate(heartbeat_replica(1300, app_status: "ok"))
    end

    test "idle CPU does not recreate before the 1200s clock threshold" do
      assert %Decision{decision: :converged} =
               evaluate(heartbeat_replica(700, app_status: "ok"), %{app_cpu_cores: 0.04})
    end

    test "needs_app_cpu?/1 only for a heartbeat placement stale past the threshold with a fresh pump" do
      heartbeat = %{health_check_strategy: :heartbeat}

      assert Reconciler.needs_app_cpu?(%{project: heartbeat, replica: heartbeat_replica(1300)})
      refute Reconciler.needs_app_cpu?(%{project: heartbeat, replica: heartbeat_replica(60)})

      refute Reconciler.needs_app_cpu?(%{
               project: %{health_check_strategy: :http},
               replica: heartbeat_replica(1300)
             })

      stale_pump =
        heartbeat_replica(1300,
          last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -15)
        )

      refute Reconciler.needs_app_cpu?(%{project: heartbeat, replica: stale_pump})

      refute Reconciler.needs_app_cpu?(%{
               project: heartbeat,
               replica: replica(app_last_heartbeat_at: nil)
             })
    end
  end
end

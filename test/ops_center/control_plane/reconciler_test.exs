defmodule OpsCenter.ControlPlane.ReconcilerTest do
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.ControlPlane.Reconciler.Decision

  defp intent(opts \\ []) do
    %{
      desired_version: opts[:desired_version] || "art-v1",
      desired_config_hash: opts[:desired_config_hash] || "cfg-v1",
      replica_servers: opts[:replica_servers] || ["server1"],
      paused: opts[:paused] || false,
      health_check_grace_seconds: opts[:health_check_grace_seconds],
      deploy_coalesce_seconds: opts[:deploy_coalesce_seconds],
      desired_version_set_at: opts[:desired_version_set_at],
      max_swap_interval_seconds: opts[:max_swap_interval_seconds]
    }
  end

  defp replica(opts \\ []) do
    %{
      observed_version: opts[:observed_version] || "art-v1",
      observed_config_hash: opts[:observed_config_hash] || "cfg-v1",
      health: opts[:health] || :ok,
      swap_phase: opts[:swap_phase] || :idle,
      swap_target_version: opts[:swap_target_version],
      swap_old_version: opts[:swap_old_version],
      last_swap_error: opts[:last_swap_error],
      last_swap_phase_at: opts[:last_swap_phase_at],
      last_heartbeat_at: opts[:last_heartbeat_at] || DateTime.utc_now(),
      last_apply_attempted_at: opts[:last_apply_attempted_at],
      app_last_heartbeat_at: opts[:app_last_heartbeat_at],
      # B-982: the HOST's direct probe of the app, and when it was reported.
      # Absent on most fixtures, which is the point — no attestation must mean
      # "behave exactly as before B-982".
      app_probe_status: opts[:app_probe_status],
      app_probe_at: opts[:app_probe_at],
      # B-387: outgoing-VM self-drain signal
      drain_safe: opts[:drain_safe]
    }
  end

  # B-982: a replica the reconciler would otherwise recreate — kernel up, pump
  # heartbeat fresh, version+config converged, in-VM app clock long dead.
  defp app_dead_replica(opts \\ []) do
    replica(
      Keyword.merge(
        [
          last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          app_last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -700)
        ],
        opts
      )
    )
  end

  # B-387: a replica parked in the drain phase past the fixed cool-down.
  defp draining_replica(opts) do
    replica(
      Keyword.merge(
        [
          swap_phase: :swap_drain,
          swap_target_version: "art-v2",
          last_swap_phase_at: DateTime.shift(DateTime.utc_now(), second: -(opts[:elapsed] || 30))
        ],
        opts
      )
    )
  end

  defp ready_artifact, do: %{status: :ready}

  defp call(input) do
    Reconciler.evaluate(Map.merge(%{server_name: "server1"}, synthesize_swap_attempt(input)))
  end

  # B-012: the decider reads swap state from `ctx.swap_attempt`
  # (single source of truth — replica no longer carries swap_* columns).
  # Tests still build "replica" fixtures with swap_* fields for
  # readability; this shim turns them into the corresponding
  # SwapAttempt-shaped ctx key. If the caller explicitly passed
  # `:swap_attempt`, leave it alone (lets a test verify "attempt wins
  # over replica" by setting different values on each).
  defp synthesize_swap_attempt(%{swap_attempt: _} = input), do: input

  defp synthesize_swap_attempt(%{replica: %{swap_phase: phase} = r} = input) when phase != :idle and not is_nil(phase) do
    attempt = %{
      phase: phase,
      target_version: Map.get(r, :swap_target_version),
      # B-654: map the fixture's swap_old_version → the attempt's previous_version
      # (the degenerate-swap guard reads it).
      previous_version: Map.get(r, :swap_old_version),
      last_phase_at: Map.get(r, :last_swap_phase_at),
      error: Map.get(r, :last_swap_error),
      ended_at: nil
    }

    Map.put(input, :swap_attempt, attempt)
  end

  defp synthesize_swap_attempt(input), do: input

  # Drift on a VM-strategy project (the default) starts a phased swap.
  # For tests that want the legacy single-shot path, pass a bare-metal
  # project explicitly via `bare_metal/0`.
  defp bare_metal, do: %{deploy_strategy: :bare_metal}

  test ":no_intent when intent is nil" do
    assert %Decision{decision: :no_intent} = call(%{intent: nil, replica: nil, artifact: nil})
  end

  test ":paused short-circuits everything else" do
    assert %Decision{decision: :paused} =
             call(%{
               intent: intent(paused: true),
               replica: replica(),
               artifact: ready_artifact()
             })
  end

  test ":await_artifact when no artifact row exists" do
    assert %Decision{decision: :await_artifact} =
             call(%{intent: intent(), replica: replica(), artifact: nil})
  end

  test ":await_artifact when artifact is still building" do
    assert %Decision{decision: :await_artifact} =
             call(%{intent: intent(), replica: replica(), artifact: %{status: :building}})
  end

  test ":await_artifact when artifact failed" do
    assert %Decision{decision: :await_artifact} =
             call(%{intent: intent(), replica: replica(), artifact: %{status: :failed}})
  end

  test ":await_artifact when intent.desired_version is nil" do
    int = Map.put(intent(), :desired_version, nil)

    assert %Decision{decision: :await_artifact} =
             call(%{intent: int, replica: replica(), artifact: nil})
  end

  describe "B-172 — cold-start placement" do
    # Pre-B-172 a nil replica decided :await_heartbeat — but a ReplicaState
    # row is only ever created by a heartbeat from a running VM, so a
    # newly-registered server could never receive its first placement
    # (the 2026-06-12 server4 canary chicken-and-egg).
    test ":swap_start_new when no replica row, artifact ready, server in replica_servers" do
      assert %Decision{decision: :swap_start_new, reason: "cold start" <> _} =
               call(%{intent: intent(), replica: nil, artifact: ready_artifact()})
    end

    test ":apply_version when no replica row for a bare-metal project" do
      assert %Decision{decision: :apply_version, reason: "cold start" <> _} =
               call(%{
                 intent: intent(),
                 replica: nil,
                 artifact: ready_artifact(),
                 project: bare_metal()
               })
    end

    test ":swap_start_new for an empty seeded replica (health unknown, no observed_version)" do
      # Built literally: the replica/1 helper's `opts[...] || default`
      # turns an explicit nil observed_version back into a hash.
      rep = %{
        observed_version: nil,
        observed_config_hash: nil,
        health: :unknown,
        swap_phase: :idle,
        swap_target_version: nil,
        swap_old_version: nil,
        last_swap_error: nil,
        last_swap_phase_at: nil,
        last_heartbeat_at: nil,
        last_apply_attempted_at: nil
      }

      assert %Decision{decision: :swap_start_new, reason: "cold start" <> _} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test ":await_heartbeat when no replica row and server NOT in replica_servers" do
      assert %Decision{decision: :await_heartbeat} =
               call(%{
                 intent: intent(replica_servers: ["server2"]),
                 replica: nil,
                 artifact: ready_artifact()
               })
    end

    test ":await_heartbeat when no replica row and server_name is unknown (fails closed)" do
      ctx = %{intent: intent(), replica: nil, artifact: ready_artifact(), server_name: ""}

      assert %Decision{decision: :await_heartbeat} = Reconciler.evaluate(ctx)
    end

    test ":await_artifact still wins when no replica row and no ready artifact" do
      assert %Decision{decision: :await_artifact} =
               call(%{intent: intent(), replica: nil, artifact: %{status: :building}})
    end

    test "an open swap attempt drives the phase machinery, not a re-dispatch of phase 1" do
      # In-flight first placement: attempt opened by the cold-start
      # dispatch, replica still nil (no heartbeat yet). The decider must
      # follow the attempt's phase — re-deciding :swap_start_new every
      # tick would re-dispatch (and re-assemble) forever.
      attempt = %{
        phase: :swap_health_check_new,
        target_version: "art-v1",
        last_phase_at: DateTime.utc_now(),
        error: nil,
        ended_at: nil
      }

      assert %Decision{decision: :swap_health_check_new} =
               call(%{
                 intent: intent(),
                 replica: nil,
                 artifact: ready_artifact(),
                 swap_attempt: attempt
               })
    end

    test "B-694: a cold-start :swap_start_new attempt with NO replica row keeps driving (no crash)" do
      # The 2026-07-22 fleet incident. A first placement has an open attempt at
      # :swap_start_new but no ReplicaState row until the new VM heartbeats. The
      # B-654 degenerate-swap guard spelled its left operand as
      # `(is_binary(target) and replica)`, which is `nil` — not a boolean — when
      # replica is nil, so the following `and` raised BadBooleanError and took
      # down the Reconciler.Loop GenServer for EVERY project until the placement
      # was removed. It must decide :swap_start_new and keep driving instead.
      attempt = %{
        phase: :swap_start_new,
        target_version: "art-v1",
        previous_version: nil,
        last_phase_at: DateTime.utc_now(),
        error: ":distributing",
        ended_at: nil
      }

      assert %Decision{decision: :swap_start_new} =
               call(%{
                 intent: intent(),
                 replica: nil,
                 artifact: ready_artifact(),
                 swap_attempt: attempt
               })
    end
  end

  test ":swap_start_new when observed_version differs (VM-strategy default)" do
    rep = replica(observed_version: "art-v0")

    assert %Decision{decision: :swap_start_new} =
             call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
  end

  describe "B-229 #4 — deploy coalescing" do
    test ":await_deploy_settle mid-burst: within the window AND swapped recently" do
      # Leading-edge coalesce (2026-07-11): the debounce only holds a swap that
      # is NOT the first of a burst. A recent last_apply_attempted_at means we
      # already swapped this burst, so a fresh promotion within the window is
      # coalesced.
      rep = replica(observed_version: "art-v0", last_apply_attempted_at: DateTime.utc_now())

      int =
        intent(
          deploy_coalesce_seconds: 60,
          # rate-limit disabled so the coalesce is what does the holding here
          max_swap_interval_seconds: 0,
          desired_version_set_at: DateTime.utc_now()
        )

      assert %Decision{decision: :await_deploy_settle} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test "leading edge: first deploy swaps immediately even within the window (nil last_apply)" do
      # An isolated / first deploy — the replica has never swapped — must NOT be
      # delayed by the coalesce window. This is the behaviour the leading-edge
      # change restores: no burst to collapse yet, so go now.
      rep = replica(observed_version: "art-v0", last_apply_attempted_at: nil)

      int =
        intent(
          deploy_coalesce_seconds: 60,
          max_swap_interval_seconds: 0,
          desired_version_set_at: DateTime.utc_now()
        )

      assert %Decision{decision: :swap_start_new} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test "leading edge: swaps immediately when the last swap is older than the window" do
      # Quiet for longer than one window → the previous burst has drained, so
      # this promotion is a fresh burst's leading edge and fires immediately.
      rep =
        replica(
          observed_version: "art-v0",
          last_apply_attempted_at: DateTime.shift(DateTime.utc_now(), minute: -2)
        )

      int =
        intent(
          deploy_coalesce_seconds: 60,
          max_swap_interval_seconds: 0,
          desired_version_set_at: DateTime.utc_now()
        )

      assert %Decision{decision: :swap_start_new} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test ":swap_start_new once the coalesce window has passed" do
      rep = replica(observed_version: "art-v0")

      int =
        intent(
          deploy_coalesce_seconds: 60,
          desired_version_set_at: DateTime.shift(DateTime.utc_now(), minute: -2)
        )

      assert %Decision{decision: :swap_start_new} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test ":swap_start_new immediately when coalescing is disabled (deploy_coalesce_seconds: 0)" do
      rep = replica(observed_version: "art-v0")

      int = intent(deploy_coalesce_seconds: 0, desired_version_set_at: DateTime.utc_now())

      assert %Decision{decision: :swap_start_new} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test ":swap_start_new when desired_version_set_at is nil (legacy row, never delayed)" do
      rep = replica(observed_version: "art-v0")

      int = intent(deploy_coalesce_seconds: 60, desired_version_set_at: nil)

      assert %Decision{decision: :swap_start_new} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test ":await_swap_ratelimit when the last swap was within max_swap_interval (coalesce passed)" do
      # Drift + coalesce disabled (so we're past the debounce) + the last swap
      # for this replica was 10s ago < the 600s interval → hold to bound cadence.
      rep = replica(observed_version: "art-v0", last_apply_attempted_at: DateTime.utc_now())

      int =
        intent(
          deploy_coalesce_seconds: 0,
          max_swap_interval_seconds: 600,
          desired_version_set_at: DateTime.utc_now()
        )

      assert %Decision{decision: :await_swap_ratelimit} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test ":swap_start_new once max_swap_interval has elapsed since the last swap" do
      rep =
        replica(
          observed_version: "art-v0",
          last_apply_attempted_at: DateTime.shift(DateTime.utc_now(), second: -700)
        )

      int =
        intent(
          deploy_coalesce_seconds: 0,
          max_swap_interval_seconds: 600,
          desired_version_set_at: DateTime.utc_now()
        )

      assert %Decision{decision: :swap_start_new} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test ":swap_start_new when the rate-limit is disabled (max_swap_interval_seconds: 0)" do
      rep = replica(observed_version: "art-v0", last_apply_attempted_at: DateTime.utc_now())

      int =
        intent(
          deploy_coalesce_seconds: 0,
          max_swap_interval_seconds: 0,
          desired_version_set_at: DateTime.utc_now()
        )

      assert %Decision{decision: :swap_start_new} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test ":swap_start_new when last_apply_attempted_at is nil (first deploy never rate-limited)" do
      rep = replica(observed_version: "art-v0", last_apply_attempted_at: nil)

      int =
        intent(
          deploy_coalesce_seconds: 0,
          max_swap_interval_seconds: 600,
          desired_version_set_at: DateTime.utc_now()
        )

      assert %Decision{decision: :swap_start_new} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test "coalesce window takes precedence over the swap rate-limit" do
      # Within the coalesce window AND a recent swap: the debounce wins (it's
      # checked first), so the decision is :await_deploy_settle, not ratelimit.
      rep = replica(observed_version: "art-v0", last_apply_attempted_at: DateTime.utc_now())

      int =
        intent(
          deploy_coalesce_seconds: 60,
          max_swap_interval_seconds: 600,
          desired_version_set_at: DateTime.utc_now()
        )

      assert %Decision{decision: :await_deploy_settle} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end

    test "coalescing never delays self-heal of a :down, heartbeat-stale VM" do
      rep =
        replica(
          observed_version: "art-v0",
          health: :down,
          last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -10)
        )

      int =
        intent(
          deploy_coalesce_seconds: 60,
          desired_version_set_at: DateTime.utc_now()
        )

      # The :down + stale-heartbeat self-heal path is evaluated before the
      # routine version-drift coalesce gate, so recovery is immediate.
      assert %Decision{decision: :swap_start_new} =
               call(%{intent: int, replica: rep, artifact: ready_artifact()})
    end
  end

  test ":apply_version (legacy single-shot) when observed_version differs for a bare-metal project" do
    rep = replica(observed_version: "art-v0")

    assert %Decision{decision: :apply_version} =
             call(%{
               intent: intent(),
               replica: rep,
               artifact: ready_artifact(),
               project: bare_metal()
             })
  end

  test ":apply_config when version matches but config_hash differs" do
    rep = replica(observed_config_hash: "cfg-v0")

    assert %Decision{decision: :apply_config} =
             call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
  end

  test ":bare_metal_in_flight suppresses repeated apply_config until post-attempt heartbeat" do
    heartbeat_before_attempt = DateTime.shift(DateTime.utc_now(), minute: -2)
    recent_attempt = DateTime.shift(DateTime.utc_now(), second: -10)

    rep =
      replica(
        observed_config_hash: "cfg-v0",
        last_heartbeat_at: heartbeat_before_attempt,
        last_apply_attempted_at: recent_attempt
      )

    assert %Decision{decision: :bare_metal_in_flight} =
             call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
  end

  describe "B-8: a failed in-place restart is retried soon" do
    test "with a retry due, config drift re-dispatches :apply_config despite the in-flight stamp" do
      rep =
        replica(
          observed_config_hash: "cfg-v0",
          last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -2),
          last_apply_attempted_at: DateTime.shift(DateTime.utc_now(), second: -20)
        )

      assert %Decision{decision: :apply_config, metadata: %{apply_retry: 2}} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact(), apply_retry: 2})
    end

    test "without one, the in-flight hold is unchanged" do
      rep =
        replica(
          observed_config_hash: "cfg-v0",
          last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -2),
          last_apply_attempted_at: DateTime.shift(DateTime.utc_now(), second: -20)
        )

      assert %Decision{decision: :bare_metal_in_flight} =
               call(%{
                 intent: intent(),
                 replica: rep,
                 artifact: ready_artifact(),
                 apply_retry: nil
               })
    end
  end

  test ":apply_config refires after post-attempt heartbeat still reports old config hash" do
    heartbeat_after_attempt = DateTime.utc_now()
    recent_attempt = DateTime.shift(heartbeat_after_attempt, second: -10)

    rep =
      replica(
        observed_config_hash: "cfg-v0",
        last_heartbeat_at: heartbeat_after_attempt,
        last_apply_attempted_at: recent_attempt
      )

    assert %Decision{decision: :apply_config} =
             call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
  end

  test ":apply_config refires after config-apply hard timeout" do
    stale_attempt = DateTime.shift(DateTime.utc_now(), second: -301)
    stale_heartbeat = DateTime.shift(DateTime.utc_now(), second: -400)

    rep =
      replica(
        observed_config_hash: "cfg-v0",
        last_heartbeat_at: stale_heartbeat,
        last_apply_attempted_at: stale_attempt
      )

    assert %Decision{decision: :apply_config} =
             call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
  end

  test "config drift is ignored if either side's hash is nil (still converging)" do
    rep = replica(observed_config_hash: nil)

    decision = call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    assert decision.decision in [:converged, :await_heartbeat]
    refute decision.decision == :apply_config
  end

  test ":await_heartbeat when version + config match but health is :degraded" do
    rep = replica(health: :degraded)

    assert %Decision{decision: :await_heartbeat} =
             call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
  end

  test ":await_heartbeat when health is :down but heartbeat is fresh (transient blip)" do
    # Watchdog hasn't promoted to :down yet, or it just did and the VM
    # is still expected to come back. Don't yank the rug from under it.
    rep = replica(health: :down, last_heartbeat_at: DateTime.utc_now())

    assert %Decision{decision: :await_heartbeat} =
             call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
  end

  test ":swap_start_new when health is :down AND heartbeat is stale (VM is gone)" do
    # The reconciler can't loop on :await_heartbeat forever — the VM
    # is dead, no fresh heartbeat will land. Treat observed as missing
    # and dispatch a fresh swap (manifest §1.5 self-healing).
    stale = DateTime.shift(DateTime.utc_now(), minute: -2)
    rep = replica(health: :down, last_heartbeat_at: stale)

    assert %Decision{decision: :swap_start_new} =
             call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
  end

  test "B-122 #4: :await_heartbeat when host confirms the VM is running (don't swap a live VM)" do
    # A stale GUEST heartbeat is not proof the VM is gone. If the host
    # (fusebox) confirms it running, await app recovery instead of a
    # destructive recreate-swap (the 2026-06-08 build_agent flap).
    stale = DateTime.shift(DateTime.utc_now(), minute: -2)
    rep = replica(health: :down, last_heartbeat_at: stale)

    assert %Decision{decision: :await_heartbeat} =
             call(%{
               intent: intent(),
               replica: rep,
               artifact: ready_artifact(),
               host_vm_running: true
             })
  end

  test "B-122 #4: :swap_start_new when host confirms the VM is gone (self-heal preserved)" do
    stale = DateTime.shift(DateTime.utc_now(), minute: -2)
    rep = replica(health: :down, last_heartbeat_at: stale)

    # host_vm_running false (also the fail-safe for RPC errors / unknown) →
    # behave exactly as before: the VM is gone, dispatch a fresh swap.
    assert %Decision{decision: :swap_start_new} =
             call(%{
               intent: intent(),
               replica: rep,
               artifact: ready_artifact(),
               host_vm_running: false
             })
  end

  test "B-122 #1: :await_heartbeat when the builder has a fresh in-flight build (don't reap mid-build)" do
    # The builder VM's heartbeat went stale under compile CPU load, but a
    # build is actively in flight (fresh :building row). Recreate-swapping
    # now kills the build; await the heartbeat's recovery instead.
    stale = DateTime.shift(DateTime.utc_now(), minute: -2)
    rep = replica(health: :down, last_heartbeat_at: stale)

    assert %Decision{decision: :await_heartbeat} =
             call(%{
               intent: intent(),
               replica: rep,
               artifact: ready_artifact(),
               build_in_flight: true
             })
  end

  test "B-122 #1: :swap_start_new when no fresh build is in flight (self-heal preserved)" do
    # build_in_flight false/nil (incl. a zombie :building row, which the Loop
    # does not count) → behave as before: the dead builder gets a fresh swap.
    stale = DateTime.shift(DateTime.utc_now(), minute: -2)
    rep = replica(health: :down, last_heartbeat_at: stale)

    assert %Decision{decision: :swap_start_new} =
             call(%{
               intent: intent(),
               replica: rep,
               artifact: ready_artifact(),
               build_in_flight: false
             })
  end

  describe "B-733 — quiesce the sidecar builder before a recreate swap" do
    # The 2026-07-26 shape: a NORMAL version deploy (replica healthy,
    # desired_version advanced) on the sidecar builder. B-122 #1 already
    # refused this on the `:down` self-heal path, but a healthy replica never
    # consulted it, so the swap stopped the VM mid-compile — truncating the
    # shared cache and leaving a schema_migrations lock held by a dead client.
    defp sidecar_project, do: %{sidecar_path: "/dev/zvol/rpool/build/cache", health_check_strategy: :heartbeat}

    defp plain_project, do: %{sidecar_path: nil, health_check_strategy: :heartbeat}

    defp drifted, do: replica(observed_version: "art-v0")

    defp deploy_ctx(opts) do
      # Keyword.has_key? rather than `opts[:set_at] || default` — an explicitly
      # passed nil is a real case here (intents predating the column) and must
      # not collapse into the default.
      set_at =
        if Keyword.has_key?(opts, :set_at),
          do: opts[:set_at],
          else: DateTime.shift(DateTime.utc_now(), minute: -1)

      %{
        intent: intent(desired_version: "art-v1", desired_version_set_at: set_at),
        replica: drifted(),
        artifact: ready_artifact(),
        project: opts[:project] || sidecar_project(),
        build_in_flight: opts[:build_in_flight]
      }
    end

    test "holds the swap while a build is in flight" do
      assert %Decision{decision: :await_build_quiesce} =
               call(deploy_ctx(build_in_flight: true))
    end

    test "proceeds normally when no build is in flight" do
      assert %Decision{decision: :swap_start_new} =
               call(deploy_ctx(build_in_flight: false))
    end

    test "a nil build_in_flight (not a sidecar project, never computed) proceeds" do
      assert %Decision{decision: :swap_start_new} =
               call(deploy_ctx(build_in_flight: nil))
    end

    test "does NOT hold a non-sidecar project even with a build in flight" do
      # Only a recreate swap kills work — a blue-green project starts the new
      # VM alongside the old, so there is nothing to quiesce.
      assert %Decision{decision: :swap_start_new} =
               call(deploy_ctx(build_in_flight: true, project: plain_project()))
    end

    test "the hold is BOUNDED — past the cap the swap proceeds anyway" do
      # build_agent is never reliably idle on a busy fleet. An unbounded
      # quiesce would mean it could never deploy at all, which is worse than a
      # rare interrupted build (B-574 is this same trap on drain_when_idle).
      old = DateTime.shift(DateTime.utc_now(), hour: -1)

      assert %Decision{decision: :swap_start_new} =
               call(deploy_ctx(build_in_flight: true, set_at: old))
    end

    test "just inside the cap still holds" do
      recent = DateTime.shift(DateTime.utc_now(), second: -1_799)

      assert %Decision{decision: :await_build_quiesce} =
               call(deploy_ctx(build_in_flight: true, set_at: recent))
    end

    test "the cap is runtime-tunable without a deploy" do
      Application.put_env(:ops_center, :build_quiesce_max_seconds, 10)

      assert %Decision{decision: :swap_start_new} =
               call(deploy_ctx(build_in_flight: true))
    after
      Application.delete_env(:ops_center, :build_quiesce_max_seconds)
    end

    test "a nil desired_version_set_at fails OPEN (proceeds), not closed" do
      # Older intents predate the column. Missing data must not hold a deploy
      # forever — fail open to the pre-B-733 behaviour.
      assert %Decision{decision: :swap_start_new} =
               call(deploy_ctx(build_in_flight: true, set_at: nil))
    end

    test "the reason names the wait and the cap so the hold explains itself" do
      assert %Decision{reason: reason} = call(deploy_ctx(build_in_flight: true))

      assert reason =~ "build in flight"
      assert reason =~ "3600"
    end
  end

  test ":apply_version (legacy) when bare-metal replica is :down + heartbeat stale" do
    stale = DateTime.shift(DateTime.utc_now(), minute: -2)
    rep = replica(health: :down, last_heartbeat_at: stale)

    assert %Decision{decision: :apply_version} =
             call(%{
               intent: intent(),
               replica: rep,
               artifact: ready_artifact(),
               project: bare_metal()
             })
  end

  test ":bare_metal_in_flight suppresses stale-heartbeat redeploy during cool-down" do
    # Fusebox is mid-self-restart; heartbeat gap is expected. Don't
    # race the restart with another apply.
    stale = DateTime.shift(DateTime.utc_now(), minute: -2)
    recent_attempt = DateTime.shift(DateTime.utc_now(), second: -10)

    rep =
      replica(
        health: :down,
        last_heartbeat_at: stale,
        last_apply_attempted_at: recent_attempt
      )

    assert %Decision{decision: :bare_metal_in_flight} =
             call(%{
               intent: intent(),
               replica: rep,
               artifact: ready_artifact(),
               project: bare_metal()
             })
  end

  test ":converged when everything matches" do
    assert %Decision{decision: :converged} =
             call(%{intent: intent(), replica: replica(), artifact: ready_artifact()})
  end

  describe "B-284 — no false converge on pump-only health" do
    test ":converged when the in-VM app heartbeat is fresh" do
      rep = replica(app_last_heartbeat_at: DateTime.utc_now())

      assert %Decision{decision: :converged} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test ":await_heartbeat when the in-VM app heartbeat is stale but within the recreate window (transient)" do
      # The Fusebox pump keeps last_heartbeat_at + health=ok fresh (VM process
      # up), but the app inside went quiet. Stale past 240s (B-284: stop the
      # false :converged) yet under the 600s B-337 recreate threshold → wait,
      # a transient blip recovers on its own.
      rep =
        replica(
          last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          app_last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -5)
        )

      assert %Decision{decision: :await_heartbeat, reason: reason} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})

      assert reason =~ "B-284"
    end

    test ":converged for a pump-only replica (app_last_heartbeat_at nil) — guard skipped, never deadlocks" do
      rep = replica(app_last_heartbeat_at: nil)

      assert %Decision{decision: :converged} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end
  end

  describe "2026-06-25 — an HTTP project never converges on a never-started app (exampleapp outage)" do
    test "HTTP project + nil app clock → :await_heartbeat, NOT :converged" do
      # A web VM hung in migrate: kernel + pump up (observed==desired, pump health
      # :ok) but the app never started → never posted an in-VM heartbeat (nil app
      # clock). Pre-fix this converged (nil exempt as 'pump-only') and the swap
      # reaped the last serving VM → exampleapp 503. An HTTP project must HOLD.
      rep =
        replica(last_heartbeat_at: DateTime.utc_now(), health: :ok, app_last_heartbeat_at: nil)

      assert %Decision{decision: :await_heartbeat, reason: reason} =
               call(%{
                 intent: intent(),
                 replica: rep,
                 artifact: ready_artifact(),
                 project: %{health_check_strategy: :http}
               })

      assert reason =~ "never posted an in-VM"
    end

    test "non-HTTP project (:heartbeat) + nil app clock → :converged (pump-only, unchanged)" do
      # build/parse/ingest serve no HTTP and converge pump-only by design (B-126);
      # a nil app clock is normal for them and must stay exempt.
      rep =
        replica(last_heartbeat_at: DateTime.utc_now(), health: :ok, app_last_heartbeat_at: nil)

      assert %Decision{decision: :converged} =
               call(%{
                 intent: intent(),
                 replica: rep,
                 artifact: ready_artifact(),
                 project: %{health_check_strategy: :heartbeat}
               })
    end

    test "HTTP project + fresh app clock → :converged (healthy web VM, fast path)" do
      rep = replica(app_last_heartbeat_at: DateTime.utc_now())

      assert %Decision{decision: :converged} =
               call(%{
                 intent: intent(),
                 replica: rep,
                 artifact: ready_artifact(),
                 project: %{health_check_strategy: :http}
               })
    end
  end

  describe "B-982 — the host's direct probe refutes an app-dead verdict" do
    # The 2026-08-07 shape. Every VM on server5 looked dead for exactly one
    # reason: their heartbeats travel through a `be_ops_center` backend on their
    # own host, and it was pointing at a reaped address. The apps were fine.

    test "fresh host attestation holds :await_app_attested instead of recreating" do
      rep =
        app_dead_replica(
          app_probe_status: "ok",
          app_probe_at: DateTime.shift(DateTime.utc_now(), second: -20)
        )

      assert %Decision{decision: :await_app_attested, reason: reason} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})

      assert reason =~ "ANSWERED"
      assert reason =~ "B-982"
    end

    test "NEGATIVE CONTROL: the identical fixture WITHOUT the attestation still recreates" do
      # Proves the hold above is the attestation doing the work, not the fixture
      # failing to reach the recreate branch at all.
      assert %Decision{decision: :recreate_app_dead} =
               call(%{intent: intent(), replica: app_dead_replica(), artifact: ready_artifact()})
    end

    test "a STALE attestation does not hold — the veto expires on its own" do
      # The single most important safety property. fusebox stops sending the
      # field once its own reading ages out, so `app_probe_at` stops advancing;
      # if that did not expire here, a wedged prober would pin "the app is fine"
      # over a genuinely dead app forever.
      rep =
        app_dead_replica(
          app_probe_status: "ok",
          app_probe_at: DateTime.shift(DateTime.utc_now(), minute: -10)
        )

      assert %Decision{decision: :recreate_app_dead} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test "a NEGATIVE probe corroborates the recreate rather than blocking it" do
      # The host tried too and could not reach the app. That is agreement, not
      # a veto — this is what a genuinely dead app looks like.
      rep =
        app_dead_replica(
          app_probe_status: "unreachable",
          app_probe_at: DateTime.utc_now()
        )

      assert %Decision{decision: :recreate_app_dead} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test "an answered-but-unhealthy probe (5xx) does not hold" do
      rep = app_dead_replica(app_probe_status: "http_error", app_probe_at: DateTime.utc_now())

      assert %Decision{decision: :recreate_app_dead} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test "the attestation never produces :converged — the reporting path is still broken" do
      # A held VM is not a healthy one. The guest heartbeat is still missing,
      # which is a real fault; B-982 only denies us the right to kill the VM
      # over it, and RecreateSuppressed alerts on a sustained hold.
      rep =
        app_dead_replica(app_probe_status: "ok", app_probe_at: DateTime.utc_now())

      refute match?(
               %Decision{decision: :converged},
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
             )
    end

    test "a fresh attestation does NOT rescue a replica with a stale PUMP heartbeat" do
      # `heartbeat_stale?` is tested earlier in the cond and must keep winning:
      # if fusebox itself has gone quiet we know nothing about that host, and a
      # leftover attestation must not be read as current news.
      rep =
        app_dead_replica(
          last_heartbeat_at: DateTime.shift(DateTime.utc_now(), minute: -5),
          app_probe_status: "ok",
          app_probe_at: DateTime.utc_now()
        )

      assert %Decision{decision: :await_heartbeat} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    # The kill switch lives in its own async: false module — it toggles global
    # application env (see reconciler_app_probe_gate_test.exs).
  end

  describe "B-337 — self-heal a kernel-up-but-app-dead replica" do
    test ":recreate_app_dead when the in-VM app heartbeat is stale past the recreate threshold" do
      # Kernel up (pump health=ok, fresh pump heartbeat, observed==desired) but
      # the app has been dead well past 600s — the 3-day third_app/fourth_app shape. Recreate
      # instead of waiting forever.
      rep =
        replica(
          last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          app_last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -700)
        )

      assert %Decision{decision: :recreate_app_dead, reason: reason} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})

      assert reason =~ "B-337"
    end

    test "recreate targets the running (observed) hash so the dead VM is the one stopped" do
      rep =
        replica(
          observed_version: "art-v1",
          last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          app_last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -700)
        )

      assert %Decision{decision: :recreate_app_dead, observed_version: "art-v1"} =
               call(%{
                 intent: intent(desired_version: "art-v1"),
                 replica: rep,
                 artifact: ready_artifact()
               })
    end

    test "bare-metal app-dead does NOT recreate here (heals via its own path) — stays :await_heartbeat" do
      rep =
        replica(
          last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          app_last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -700)
        )

      assert %Decision{decision: :await_heartbeat} =
               Reconciler.evaluate(%{
                 intent: intent(),
                 replica: rep,
                 artifact: ready_artifact(),
                 server_name: "server1",
                 project: bare_metal()
               })
    end

    test "a pump-only replica (nil app clock) is never recreated, even past the threshold" do
      rep =
        replica(app_last_heartbeat_at: nil, last_heartbeat_at: DateTime.utc_now(), health: :ok)

      assert %Decision{decision: :converged} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    # B-474/B-512: a :heartbeat placement (ingest/build/parse) whose app clock is
    # stale but UNDER the conservative @heartbeat_app_dead_seconds (1200s) window
    # must NOT recreate — the busy-indexer case B-474 protected (a transiently
    # lagging clock read as death boot-looped web@s4, 2026-07-06). 700s is past the
    # 600s http/VM threshold yet well under 1200s → still exempt. (The genuinely
    # dead >1200s case now DOES recreate — see reconciler_heartbeat_recovery_test.)
    test "a :heartbeat placement with a sub-threshold STALE app clock is never recreated (B-474/B-512)" do
      rep =
        replica(
          last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          app_last_heartbeat_at: DateTime.shift(DateTime.utc_now(), second: -700)
        )

      assert %Decision{decision: :converged} =
               call(%{
                 intent: intent(),
                 replica: rep,
                 artifact: ready_artifact(),
                 project: %{health_check_strategy: :heartbeat}
               })
    end
  end

  test "decision struct populates the diagnostic fields" do
    rep = replica(observed_version: "art-v0")

    decision = call(%{intent: intent(), replica: rep, artifact: ready_artifact()})

    assert decision.desired_version == "art-v1"
    assert decision.observed_version == "art-v0"
    assert decision.health == :ok
    assert decision.metadata.server_name == "server1"
    assert is_binary(decision.reason)
  end

  test "version drift takes precedence over config drift (→ swap_start_new on VM strategy)" do
    rep =
      replica(observed_version: "art-v0", observed_config_hash: "cfg-v0")

    assert %Decision{decision: :swap_start_new} =
             call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
  end

  test "paused takes precedence over version drift" do
    rep = replica(observed_version: "art-v0")

    assert %Decision{decision: :paused} =
             call(%{
               intent: intent(paused: true),
               replica: rep,
               artifact: ready_artifact()
             })
  end

  test "await_artifact takes precedence over version drift" do
    rep = replica(observed_version: "art-v0")

    assert %Decision{decision: :await_artifact} =
             call(%{intent: intent(), replica: rep, artifact: %{status: :pending}})
  end

  describe "phased swap (manifest §3.4.1)" do
    test "B-654: a DEGENERATE :swap_start_new (previous==target) already observed → :converged" do
      # A same-version recreate (previous==target) whose target already runs. Re-
      # dispatching would start a DUPLICATE VM → fusebox :timeout → a permanently
      # stuck previous==target :degenerate row (the 2026-07-19 server6 churn). The
      # guard converges instead, ending the attempt.
      rep =
        replica(
          observed_version: "art-v1",
          swap_phase: :swap_start_new,
          swap_target_version: "art-v1",
          swap_old_version: "art-v1"
        )

      assert %Decision{decision: :converged} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test "B-654: a REAL swap (previous!=target) whose new VM is up still drives :swap_start_new (B-111 — reaps the old VM)" do
      rep =
        replica(
          observed_version: "art-v1",
          swap_phase: :swap_start_new,
          swap_target_version: "art-v1",
          swap_old_version: "art-v0"
        )

      assert %Decision{decision: :swap_start_new} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test ":swap_health_check_new is returned while phase is :swap_health_check_new" do
      rep =
        replica(
          observed_version: "art-v0",
          swap_phase: :swap_health_check_new,
          swap_target_version: "art-v1"
        )

      assert %Decision{decision: :swap_health_check_new, swap_phase: :swap_health_check_new} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    # B-028: :swap_wait_haproxy is now an active actuator gate (not a passive
    # timer). The reconciler always returns :swap_wait_haproxy regardless of
    # elapsed time. Phase advance to :swap_drain happens in the Loop when the
    # actuator confirms HAProxy is updated.
    test ":swap_wait_haproxy always decides :swap_wait_haproxy (actuator drives phase advance)" do
      now = DateTime.utc_now()

      rep =
        replica(
          observed_version: "art-v0",
          swap_phase: :swap_wait_haproxy,
          swap_target_version: "art-v1",
          last_swap_phase_at: now
        )

      assert %Decision{decision: :swap_wait_haproxy} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test ":swap_wait_haproxy remains :swap_wait_haproxy even when elapsed time is large (B-028)" do
      stale = DateTime.shift(DateTime.utc_now(), minute: -5)

      rep =
        replica(
          observed_version: "art-v0",
          swap_phase: :swap_wait_haproxy,
          swap_target_version: "art-v1",
          last_swap_phase_at: stale
        )

      assert %Decision{decision: :swap_wait_haproxy} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test ":swap_drain advances to :swap_reap_old after the drain timer expires" do
      stale = DateTime.shift(DateTime.utc_now(), minute: -2)

      rep =
        replica(
          observed_version: "art-v0",
          swap_phase: :swap_drain,
          swap_target_version: "art-v1",
          swap_old_version: "art-v0",
          last_swap_phase_at: stale
        )

      assert %Decision{decision: :swap_reap_old} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test ":swap_rollback is returned while phase is :swap_rollback" do
      rep =
        replica(
          observed_version: "art-v0",
          swap_phase: :swap_rollback,
          swap_target_version: "art-v1",
          last_swap_error: "health failed"
        )

      assert %Decision{decision: :swap_rollback, last_swap_error: "health failed"} =
               call(%{intent: intent(), replica: rep, artifact: ready_artifact()})
    end

    test ":swap_health_check_new reason carries elapsed/grace/remaining" do
      now = DateTime.utc_now()

      rep =
        replica(
          observed_version: "art-v0",
          swap_phase: :swap_health_check_new,
          swap_target_version: "art-v1",
          last_swap_phase_at: now
        )

      decision = call(%{intent: intent(), replica: rep, artifact: ready_artifact()})

      assert decision.decision == :swap_health_check_new
      assert decision.reason =~ "elapsed="
      assert decision.reason =~ "grace="
      assert decision.reason =~ "remaining="
    end

    test "B-013: a NEW desired_version abandons the in-flight swap (intent-first precedence)" do
      # desired moved to art-v2 mid-swap, but the open attempt targets art-v1.
      # B-013 abandons the stale swap — the Loop's maybe_clear_swap_residuals
      # will end the attempt with :abandoned, and the next tick re-evaluates
      # drift against fresh intent.
      rep =
        replica(
          observed_version: "art-v0",
          swap_phase: :swap_health_check_new,
          swap_target_version: "art-v1"
        )

      decision =
        call(%{
          intent: intent(desired_version: "art-v2"),
          replica: rep,
          artifact: ready_artifact()
        })

      assert decision.decision == :converged
      assert decision.reason =~ "abandoning stale swap"
    end
  end

  describe "health_check_grace_seconds/1 + should_rollback_health_check?/2 (§5.1 #1)" do
    test "defaults to a non-trivial window when intent has no override" do
      grace = Reconciler.health_check_grace_seconds(%{intent: intent()})
      # Pinned to the documented default; if you change it, change here too.
      assert grace == 90
    end

    test "intent override wins when set to a positive integer" do
      grace =
        Reconciler.health_check_grace_seconds(%{intent: intent(health_check_grace_seconds: 180)})

      assert grace == 180
    end

    test "ignores zero/negative overrides and falls back to default" do
      assert Reconciler.health_check_grace_seconds(%{
               intent: intent(health_check_grace_seconds: 0)
             }) == 90

      assert Reconciler.health_check_grace_seconds(%{
               intent: intent(health_check_grace_seconds: -5)
             }) == 90
    end

    test "returns default when intent is missing entirely" do
      assert Reconciler.health_check_grace_seconds(%{}) == 90
      assert Reconciler.health_check_grace_seconds(nil) == 90
    end

    test "should_rollback_health_check? is false while inside the grace window" do
      refute Reconciler.should_rollback_health_check?(0, 90)
      refute Reconciler.should_rollback_health_check?(45, 90)
      refute Reconciler.should_rollback_health_check?(89, 90)
    end

    test "should_rollback_health_check? is true at and past the grace window" do
      assert Reconciler.should_rollback_health_check?(90, 90)
      assert Reconciler.should_rollback_health_check?(120, 90)
    end

    test "should_rollback_health_check? rolls back when phase timestamp is missing (:infinity)" do
      # A replica row without `last_swap_phase_at` is structurally
      # broken — we'd rather roll back than spin forever.
      assert Reconciler.should_rollback_health_check?(:infinity, 90)
    end
  end

  # B-012: the decider now reads swap state from `ctx.swap_attempt`
  # (the new SwapAttempt resource) in preference to `replica.swap_*`
  # (the legacy columns). These tests prove the new path works AND
  # that legacy fallback still works when ctx.swap_attempt is absent.
  describe "B-012 — ctx.swap_attempt takes precedence over replica.swap_* columns" do
    defp swap_attempt(opts) do
      %{
        phase: opts[:phase] || :swap_health_check_new,
        target_version: opts[:target_version] || "art-v2",
        last_phase_at: opts[:last_phase_at] || DateTime.utc_now(),
        error: opts[:error],
        ended_at: opts[:ended_at]
      }
    end

    test "reads phase from ctx.swap_attempt when present" do
      # Replica says :idle; ctx.swap_attempt says :swap_health_check_new.
      # New path wins. target_version must match intent.desired_version
      # or B-013 abandons the stale swap.
      decision =
        call(%{
          intent: intent(),
          replica: replica(swap_phase: :idle),
          artifact: ready_artifact(),
          swap_attempt: swap_attempt(phase: :swap_health_check_new, target_version: "art-v1")
        })

      assert %Decision{decision: :swap_health_check_new} = decision
      assert decision.swap_target_version == "art-v1"
    end

    test "reads target_version from ctx.swap_attempt when present (set-once contract)" do
      decision =
        call(%{
          intent: intent(),
          replica: replica(swap_phase: :swap_reap_old, swap_target_version: "stale"),
          artifact: ready_artifact(),
          swap_attempt: swap_attempt(phase: :swap_reap_old, target_version: "fresh-from-attempt")
        })

      # The §5.1 #10 stale-target footgun: legacy replica.swap_target_version
      # is "stale" but the open SwapAttempt holds "fresh-from-attempt." The
      # decider must surface the SwapAttempt's value to the actuator.
      assert decision.swap_target_version == "fresh-from-attempt"
    end

    test "reads last_phase_at from ctx.swap_attempt for timer-driven phases" do
      # `:swap_drain` advances on a wall-clock timer. Put the SwapAttempt's
      # last_phase_at well in the past; legacy replica's is fresh. The new
      # path should win → decision advances to :swap_reap_old.
      # target_version must match intent.desired_version or B-013 abandons.
      stale = DateTime.shift(DateTime.utc_now(), minute: -5)

      decision =
        call(%{
          intent: intent(),
          replica: replica(swap_phase: :swap_drain, last_swap_phase_at: DateTime.utc_now()),
          artifact: ready_artifact(),
          swap_attempt: swap_attempt(phase: :swap_drain, target_version: "art-v1", last_phase_at: stale)
        })

      assert decision.decision == :swap_reap_old
    end

    test "reads error from ctx.swap_attempt" do
      decision =
        call(%{
          intent: intent(),
          replica: replica(swap_phase: :swap_rollback, last_swap_error: "legacy-error"),
          artifact: ready_artifact(),
          swap_attempt: swap_attempt(phase: :swap_rollback, error: "fresh-error-from-attempt")
        })

      assert decision.last_swap_error == "fresh-error-from-attempt"
    end

    test "test helper auto-synthesizes swap_attempt from replica.swap_* fixtures" do
      # Sanity check: the synthesize_swap_attempt/1 helper produces a
      # ctx.swap_attempt from a replica fixture that has swap_* keys.
      # This is what lets the rest of the test file's "replica(swap_phase: ...)"
      # idiom continue to work post-B-012 — the columns are gone from
      # the schema but the fixtures are still ergonomic.
      # target_version must match intent.desired_version or B-013 abandons.
      decision =
        call(%{
          intent: intent(),
          replica:
            replica(
              swap_phase: :swap_health_check_new,
              swap_target_version: "art-v1",
              last_swap_phase_at: DateTime.utc_now()
            ),
          artifact: ready_artifact()
        })

      assert decision.decision == :swap_health_check_new
      assert decision.swap_target_version == "art-v1"
    end

    test "explicit swap_attempt: nil means 'no swap in flight' (overrides fixture)" do
      # A test that wants to disable the auto-synthesize can pass
      # `swap_attempt: nil` explicitly. The decider then sees no open
      # attempt and treats the replica as :idle regardless of what
      # the replica fixture's swap_* fields say.
      decision =
        call(%{
          intent: intent(),
          replica: replica(swap_phase: :swap_reap_old, swap_target_version: "ignored"),
          artifact: ready_artifact(),
          swap_attempt: nil
        })

      assert decision.decision == :converged
    end
  end

  describe "B-387 drain_when_idle reap gate" do
    test "standard project reaps immediately after the drain cool-down (unchanged)" do
      assert %Decision{decision: :swap_reap_old} =
               call(%{
                 intent: intent(desired_version: "art-v2"),
                 replica: draining_replica(elapsed: 30),
                 artifact: ready_artifact()
               })
    end

    test "drain_when_idle holds at :swap_wait_idle while the outgoing VM is not drain_safe" do
      assert %Decision{decision: :swap_wait_idle} =
               call(%{
                 intent: intent(desired_version: "art-v2"),
                 replica: draining_replica(elapsed: 30, drain_safe: false),
                 project: %{rollout_strategy: :drain_when_idle},
                 artifact: ready_artifact()
               })
    end

    test "drain_when_idle reaps once the outgoing VM reports drain_safe" do
      assert %Decision{decision: :swap_reap_old} =
               call(%{
                 intent: intent(desired_version: "art-v2"),
                 replica: draining_replica(elapsed: 30, drain_safe: true),
                 project: %{rollout_strategy: :drain_when_idle},
                 artifact: ready_artifact()
               })
    end

    test "drain_when_idle force-reaps past the max-drain timeout even if never idle" do
      assert %Decision{decision: :swap_reap_old} =
               call(%{
                 intent: intent(desired_version: "art-v2"),
                 # well past @max_drain_seconds (9000)
                 replica: draining_replica(elapsed: 9_100, drain_safe: false),
                 project: %{rollout_strategy: :drain_when_idle},
                 artifact: ready_artifact()
               })
    end

    test "still drains the fixed cool-down first, regardless of strategy" do
      # elapsed < @swap_drain_seconds (15) — both strategies hold at :swap_drain
      assert %Decision{decision: :swap_drain} =
               call(%{
                 intent: intent(desired_version: "art-v2"),
                 replica: draining_replica(elapsed: 5, drain_safe: true),
                 project: %{rollout_strategy: :drain_when_idle},
                 artifact: ready_artifact()
               })
    end
  end

  describe "B-396 :unplace (server dropped from the desired set)" do
    test "a live replica on a server NOT in replica_servers decides :unplace" do
      assert %Decision{decision: :unplace} =
               call(%{
                 intent: intent(replica_servers: ["server1"]),
                 replica: replica(observed_version: "art-v1"),
                 artifact: ready_artifact(),
                 server_name: "server2"
               })
    end

    test "a server still in replica_servers is unaffected (:converged)" do
      assert %Decision{decision: :converged} =
               call(%{
                 intent: intent(replica_servers: ["server1", "server2"]),
                 replica: replica(),
                 artifact: ready_artifact(),
                 server_name: "server2"
               })
    end

    test "a cold pair on a server not in replica_servers stays :await_heartbeat (no VM to remove)" do
      assert %Decision{decision: :await_heartbeat} =
               call(%{
                 intent: intent(replica_servers: ["server1"]),
                 replica: nil,
                 artifact: ready_artifact(),
                 server_name: "server2"
               })
    end

    test ":unplace takes precedence over version drift for an off-set replica" do
      assert %Decision{decision: :unplace} =
               call(%{
                 intent: intent(replica_servers: ["server1"], desired_version: "art-v2"),
                 replica: replica(observed_version: "art-old"),
                 artifact: ready_artifact(),
                 server_name: "server2"
               })
    end

    test "an in-flight swap is finished before unplacing (swap phase wins)" do
      assert %Decision{decision: :swap_health_check_new} =
               call(%{
                 intent: intent(replica_servers: ["server1"], desired_version: "art-v2"),
                 replica: replica(swap_phase: :swap_health_check_new, swap_target_version: "art-v2"),
                 artifact: ready_artifact(),
                 server_name: "server2"
               })
    end
  end

  describe "B-396 step d: composition contributes to the desired server set" do
    defp comp_project(servers) do
      %{
        id: "p-#{System.unique_integer([:positive])}",
        composition: [%{"name" => "build", "role" => "build", "servers" => servers}]
      }
    end

    test "a live replica on a COMPOSITION server (not in replica_servers) is desired → :converged, not :unplace" do
      assert %Decision{decision: :converged} =
               call(%{
                 intent: intent(replica_servers: ["server1"]),
                 replica: replica(),
                 artifact: ready_artifact(),
                 server_name: "server6",
                 project: comp_project(["server6"])
               })
    end

    test "cold-start PLACES a composition server with no replica" do
      assert %Decision{decision: :swap_start_new} =
               call(%{
                 intent: intent(replica_servers: ["server1"]),
                 replica: nil,
                 artifact: ready_artifact(),
                 server_name: "server6",
                 project: comp_project(["server6"])
               })
    end

    test "still :unplace for a server in NEITHER replica_servers NOR the composition" do
      assert %Decision{decision: :unplace} =
               call(%{
                 intent: intent(replica_servers: ["server1"]),
                 replica: replica(),
                 artifact: ready_artifact(),
                 server_name: "server2",
                 project: comp_project(["server6"])
               })
    end

    test "empty composition is byte-identical — off-set live replica still :unplace" do
      assert %Decision{decision: :unplace} =
               call(%{
                 intent: intent(replica_servers: ["server1"]),
                 replica: replica(),
                 artifact: ready_artifact(),
                 server_name: "server2",
                 project: %{id: "p-x", composition: []}
               })
    end
  end

  describe "B-410/B-397: PLACEMENT-granular gate under a materialized composition" do
    # The example_app cutover shape: composition declares (server4,"default"),
    # (server4,"ingest"), (server6,"build"). Server6 is a composition server but
    # "default" is NOT declared there. Materialization is ON (config flag).
    defp mat_project do
      %{
        id: "p-#{System.unique_integer([:positive])}",
        config: %{"placement_materialization" => "on"},
        composition: [
          %{"name" => "default", "role" => "web", "servers" => ["server4"]},
          %{"name" => "ingest", "role" => "ingest", "servers" => ["server4"]},
          %{"name" => "build", "role" => "build", "servers" => ["server6"]}
        ]
      }
    end

    test "cold (server6,\"default\") — NOT a declared placement → :await_heartbeat, NOT placed (phantom prevented)" do
      assert %Decision{decision: :await_heartbeat} =
               call(%{
                 intent: intent(replica_servers: ["server4"]),
                 replica: nil,
                 artifact: ready_artifact(),
                 server_name: "server6",
                 placement_name: "default",
                 project: mat_project()
               })
    end

    test "cold (server4,\"ingest\") — a declared placement → :swap_start_new (placed)" do
      assert %Decision{decision: :swap_start_new} =
               call(%{
                 intent: intent(replica_servers: ["server4"]),
                 replica: nil,
                 artifact: ready_artifact(),
                 server_name: "server4",
                 placement_name: "ingest",
                 project: mat_project()
               })
    end

    test "live (server6,\"default\") — undeclared placement with a running VM → :unplace (reaped)" do
      assert %Decision{decision: :unplace} =
               call(%{
                 intent: intent(replica_servers: ["server4"]),
                 replica: replica(),
                 artifact: ready_artifact(),
                 server_name: "server6",
                 placement_name: "default",
                 project: mat_project()
               })
    end

    test "live (server6,\"build\") — a declared placement → :converged" do
      assert %Decision{decision: :converged} =
               call(%{
                 intent: intent(replica_servers: ["server4"]),
                 replica: replica(),
                 artifact: ready_artifact(),
                 server_name: "server6",
                 placement_name: "build",
                 project: mat_project()
               })
    end
  end
end

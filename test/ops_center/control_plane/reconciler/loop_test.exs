defmodule OpsCenter.ControlPlane.Reconciler.LoopTest.ExitActuator do
  @moduledoc """
  B-104 test stub: an actuator whose dispatch *exits* (does not raise).
  Models the 2026-06-07 failure class — txn timeout, DBConnection
  ownership exit, :rpc brutal-kill — that used to kill the Loop with
  zero failure record.
  """
  @behaviour OpsCenter.ControlPlane.Reconciler.Actuator

  def apply_version(_ctx), do: exit(:simulated_rpc_death)
  def apply_config(_ctx), do: exit(:simulated_rpc_death)
  def swap_start_new(_ctx), do: exit(:simulated_rpc_death)
  def swap_health_check_new(_ctx), do: exit(:simulated_rpc_death)
  def swap_haproxy_converge(_ctx), do: exit(:simulated_rpc_death)
  def swap_reap(_ctx, _hash), do: exit(:simulated_rpc_death)
end

defmodule OpsCenter.ControlPlane.Reconciler.LoopTest.RestartFailedActuator do
  @moduledoc """
  B-111 test stub: `swap_start_new` fails the way fusebox's in-VM
  liveness check did on the 2026-06-07 B-103 rollout — while the VM
  actually came up seconds later. Every other primitive succeeds.
  """
  @behaviour OpsCenter.ControlPlane.Reconciler.Actuator

  def apply_version(_ctx), do: :ok
  def apply_config(_ctx), do: :ok

  def swap_start_new(_ctx), do: {:error, {:restart_failed, "beam.smp never appeared within 30s of daemon spawn"}}

  def swap_health_check_new(_ctx), do: :ok
  def swap_haproxy_converge(_ctx), do: :ok
  def swap_reap(_ctx, _hash), do: :ok
end

defmodule OpsCenter.ControlPlane.Reconciler.LoopTest.DistributingActuator do
  @moduledoc """
  B-731 test stub: `swap_start_new` returns the self-resolving precondition the
  real actuator returns while a tarball is still being copied to the target host
  (`Actuators.Fusebox.ensure_artifact_present/3` dispatches distribution and
  returns `{:error, :distributing}` for that tick on purpose).
  """
  @behaviour OpsCenter.ControlPlane.Reconciler.Actuator

  def apply_version(_ctx), do: :ok
  def apply_config(_ctx), do: :ok
  def swap_start_new(_ctx), do: {:error, :artifact_not_present}
  def swap_health_check_new(_ctx), do: :ok
  def swap_haproxy_converge(_ctx), do: :ok
  def swap_reap(_ctx, _hash), do: :ok
end

defmodule OpsCenter.ControlPlane.Reconciler.LoopTest.OkActuator do
  @moduledoc """
  B-731 test stub: every primitive succeeds. Used to prove that a change in
  outcome clears the failure backoff immediately, so it stays a backoff and
  never becomes a circuit breaker.
  """
  @behaviour OpsCenter.ControlPlane.Reconciler.Actuator

  def apply_version(_ctx), do: :ok
  def apply_config(_ctx), do: :ok
  def swap_start_new(_ctx), do: :ok
  def swap_health_check_new(_ctx), do: :ok
  def swap_haproxy_converge(_ctx), do: :ok
  def swap_reap(_ctx, _hash), do: :ok
end

defmodule OpsCenter.ControlPlane.Reconciler.LoopTest.TimeoutActuator do
  @moduledoc """
  B-5299 test stub: `swap_start_new` times out the way a Fusebox RPC does
  (`{:badrpc, :timeout}` → `{:error, :timeout}`). In production each one has
  already held the serial Loop for the whole RPC budget (up to 300 s).
  """
  @behaviour OpsCenter.ControlPlane.Reconciler.Actuator

  def apply_version(_ctx), do: :ok
  def apply_config(_ctx), do: :ok
  def swap_start_new(_ctx), do: {:error, :timeout}
  def swap_health_check_new(_ctx), do: :ok
  def swap_haproxy_converge(_ctx), do: :ok
  def swap_reap(_ctx, _hash), do: :ok
end

defmodule OpsCenter.ControlPlane.Reconciler.LoopTest do
  # async: false because we share DB state visible to the global Loop
  # (which is started by the application supervisor in test).
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.ControlPlane.Reconciler.Loop
  alias OpsCenter.ControlPlane.Reconciler.LoopTest.DistributingActuator
  alias OpsCenter.ControlPlane.Reconciler.LoopTest.ExitActuator
  alias OpsCenter.ControlPlane.Reconciler.LoopTest.OkActuator
  alias OpsCenter.ControlPlane.Reconciler.LoopTest.RestartFailedActuator
  alias OpsCenter.ControlPlane.Reconciler.LoopTest.TimeoutActuator
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Factory
  alias OpsCenter.Repo

  require Ash.Query

  setup do
    # Start a dedicated unnamed Loop with no PubSub subscription and no
    # initial seed — we drive it explicitly via reevaluate_all so the
    # tests are deterministic.
    # Supervised, not start_link + on_exit stop: the linked Loop is already
    # dying when on_exit runs, so the alive?-then-stop raced into :noproc.
    pid = start_supervised!({Loop, name: nil, subscribe?: false, seed?: false})
    %{loop: pid}
  end

  describe "decision caching" do
    test "first reevaluate writes a row, second reevaluate without changes does not", %{
      loop: loop
    } do
      project = Factory.create!(:project, %{slug: "loop-#{int()}"})
      server = Factory.create!(:server, %{name: "loop-srv-#{int()}"})

      intent =
        ProjectIntent
        |> Ash.Changeset.for_create(
          :upsert_for_project,
          %{
            project_id: project.id,
            desired_version: "art-x",
            replica_servers: [server.name]
          },
          authorize?: false
        )
        |> Ash.create!()

      # First evaluation: intent exists, no artifact -> :await_artifact, must
      # write a row (cache was empty).
      :ok = Loop.reevaluate_all(loop)
      assert decision_count(project.id, server.id) == 1
      assert latest_decision_atom(project.id, server.id) == :await_artifact

      # Second evaluation with no input changes -> cache hit, no row.
      :ok = Loop.reevaluate_all(loop)
      assert decision_count(project.id, server.id) == 1

      # Add the artifact and a fresh replica heartbeat -> decision should
      # transition to :converged, and a new row must be written.
      BuildArtifact
      |> Ash.Changeset.for_create(
        :create,
        %{
          project_id: project.id,
          artifact_hash: "art-x",
          status: :ready,
          present_on_servers: [server.name]
        },
        authorize?: false
      )
      |> Ash.create!()

      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: server.id,
          vm_name: "vm",
          observed_version: "art-x",
          observed_config_hash: intent.desired_config_hash,
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()

      :ok = Loop.reevaluate_all(loop)
      assert decision_count(project.id, server.id) == 2
      assert latest_decision_atom(project.id, server.id) == :converged
    end

    test "all decisions are persisted with shadow: true", %{loop: loop} do
      project = Factory.create!(:project, %{slug: "loop-shadow-#{int()}"})
      server = Factory.create!(:server, %{name: "loop-shadow-srv-#{int()}"})

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_version: "art-y",
          replica_servers: [server.name]
        },
        authorize?: false
      )
      |> Ash.create!()

      :ok = Loop.reevaluate_all(loop)

      [decision] =
        ReconcilerDecision
        |> Ash.read!(authorize?: false)
        |> Enum.filter(&(&1.project_id == project.id))

      assert decision.shadow == true
    end

    test "intent with paused: true caches :paused", %{loop: loop} do
      project = Factory.create!(:project, %{slug: "loop-pause-#{int()}"})
      server = Factory.create!(:server, %{name: "loop-pause-srv-#{int()}"})

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_version: "art-p",
          replica_servers: [server.name],
          paused: true
        },
        authorize?: false
      )
      |> Ash.create!()

      :ok = Loop.reevaluate_all(loop)
      assert latest_decision_atom(project.id, server.id) == :paused
      cache = Loop.cache(loop)
      # Cache key now includes swap_phase (manifest §3.4.1) — :idle for a paused replica.
      assert cache[{project.id, server.id, "default"}] == {:paused, "art-p", nil, :idle}
    end
  end

  describe "B-104 dispatch resilience" do
    setup do
      prev_mode = Application.get_env(:ops_center, :reconciler_mode)
      prev_actuator = Application.get_env(:ops_center, :reconciler_actuator)

      on_exit(fn ->
        restore_env(:reconciler_mode, prev_mode)
        restore_env(:reconciler_actuator, prev_actuator)
      end)

      :ok
    end

    test "an actuator that exits does not kill the Loop and records a named failure", %{
      loop: loop
    } do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.put_env(:ops_center, :reconciler_actuator, ExitActuator)

      {project, server} = swap_drift_scenario()

      log = capture_log(fn -> assert :ok = Loop.reevaluate_all(loop) end)

      # The Loop survives the exit (manifest §5.1 #9: a control loop that
      # dies on a single actuation is the opposite of self-healing) ...
      assert Process.alive?(loop)
      assert log =~ "exit"

      # ... and the failure is a named record on the decision row, not a
      # silent death (the 2026-06-07 example_app dispatch vanished with no
      # outcome line and no error).
      {:ok, decision} = ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)

      assert decision.decision == :swap_start_new
      assert decision.actuator_outcome == :failed
      assert decision.actuator_error =~ "exit"
      assert decision.actuator_error =~ "simulated_rpc_death"
    end

    test "a successful swap_start_new dispatch creates the SwapAttempt row", %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      # Default test actuator is Noop — every primitive returns :ok.
      Application.delete_env(:ops_center, :reconciler_actuator)

      {project, server} = swap_drift_scenario()

      :ok = Loop.reevaluate_all(loop)

      {:ok, attempt} =
        SwapAttempt
        |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id and is_nil(ended_at))
        |> Ash.read_one(authorize?: false)

      assert attempt, "no deploy may converge with zero SwapAttempt rows (B-104)"
      assert attempt.target_version == "art-new"
      assert attempt.previous_version == "art-old"
      assert attempt.phase == :swap_health_check_new
    end
  end

  describe "B-8: retry schedule after a failed in-place restart" do
    test "only migrate and restart failures count" do
      assert Loop.retryable_apply_error?(~s({:migrate_failed, "lock timeout"}))
      assert Loop.retryable_apply_error?(~s({:restart_failed, "beam never appeared"}))
      refute Loop.retryable_apply_error?(":timeout")
      refute Loop.retryable_apply_error?(nil)
    end

    test "a retry is due 15, 30, then 60 s after the 1st, 2nd and 3rd failure, then never" do
      failed_at = 1_000_000

      for {attempts, wait_ms} <- [{1, 15_000}, {2, 30_000}, {3, 60_000}] do
        entry = %{config_hash: "cfg-v1", attempts: attempts, failed_at_ms: failed_at}
        refute Loop.apply_retry(entry, "cfg-v1", failed_at + wait_ms - 1)
        assert Loop.apply_retry(entry, "cfg-v1", failed_at + wait_ms) == attempts + 1
      end

      entry = %{config_hash: "cfg-v1", attempts: 4, failed_at_ms: failed_at}
      refute Loop.apply_retry(entry, "cfg-v1", failed_at + 3_600_000)
    end

    test "a different desired config hash is a new target: no retry from the old failure" do
      entry = %{config_hash: "cfg-v1", attempts: 1, failed_at_ms: 0}
      refute Loop.apply_retry(entry, "cfg-v2", 60_000)
      refute Loop.apply_retry(nil, "cfg-v1", 60_000)
    end
  end

  describe "dispatch outcomes" do
    test "every Dispatch skip maps to :not_attempted, never a CaseClauseError" do
      # 2026-10-20: `{:not_attempted, :apply_in_flight}` (B-2023) crashed the
      # Loop on every re-evaluation — ops_center's error_rate_spike.
      assert Loop.dispatch_outcome({:not_attempted, :apply_in_flight}) ==
               {:not_attempted, "apply_in_flight"}

      assert Loop.dispatch_outcome({:not_attempted, :advisory_lock_held}) ==
               {:not_attempted, "advisory_lock_held"}

      assert Loop.dispatch_outcome({:ok, :ok, nil}) == {:ok, nil}
      assert Loop.dispatch_outcome({:failed, "boom"}) == {:failed, "boom"}
    end
  end

  describe "B-731 repeated-identical-failure backoff" do
    setup do
      prev_mode = Application.get_env(:ops_center, :reconciler_mode)
      prev_actuator = Application.get_env(:ops_center, :reconciler_actuator)

      on_exit(fn ->
        restore_env(:reconciler_mode, prev_mode)
        restore_env(:reconciler_actuator, prev_actuator)
      end)

      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.put_env(:ops_center, :reconciler_actuator, RestartFailedActuator)
      :ok
    end

    defp swap_start_new_rows(project_id) do
      import Ecto.Query

      Repo.aggregate(
        from(d in "reconciler_decisions",
          where: d.project_id == type(^project_id, :binary_id) and d.decision == "swap_start_new"
        ),
        :count
      )
    end

    test "an identically-failing dispatch stops being re-dispatched every tick", %{loop: loop} do
      {project, _server} = swap_drift_scenario()

      # 10 evaluations against an actuator that always fails the same way.
      # Pre-B-731 every one of them dispatched and wrote a row — that is the
      # 20,603-failed-dispatch / 202-hour pattern measured over 14 days in prod.
      capture_log(fn -> for _ <- 1..10, do: :ok = Loop.reevaluate_all(loop) end)

      rows = swap_start_new_rows(project.id)

      assert rows < 10,
             "a persistently-failing dispatch must back off, got #{rows} rows from 10 ticks"

      assert rows >= 1, "it must still have tried — backoff is not a circuit breaker"
    end

    test "a self-resolving precondition keeps dispatching where a hard error would have backed off",
         %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_actuator, DistributingActuator)

      {project, _server} = swap_drift_scenario()

      capture_log(fn -> for _ <- 1..10, do: :ok = Loop.reevaluate_all(loop) end)

      rows = swap_start_new_rows(project.id)

      # `:artifact_not_present` / `:distributing` are an AWAIT, not a failure —
      # the actuator has already dispatched distribution and the retry is how the
      # deploy proceeds. Backing off at 3 would add 30s, then 60s, to a healthy
      # deploy while a ~169 MB tarball copies. A hard error backs off at 3 and
      # yields <10 rows over these same 10 ticks (test above); this must not.
      assert rows == 10,
             "a self-resolving precondition must not be rate-limited during its grace, got #{rows}/10"
    end

    test "an RPC timeout backs off after its first occurrence (B-5299)", %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_actuator, TimeoutActuator)

      {project, _server} = swap_drift_scenario()

      capture_log(fn -> for _ <- 1..10, do: :ok = Loop.reevaluate_all(loop) end)

      # Each timeout already held the serial Loop for the full RPC budget; the
      # next tick must give other projects their turn instead of retrying it.
      # Two rows, not one: the first dispatch opens the SwapAttempt (B-111), so
      # the second tick's decision carries swap_phase and is a new backoff key.
      # A hard error needs three identical failures per key (4 rows, above).
      assert swap_start_new_rows(project.id) == 2
    end

    test "backoff never stops convergence: the attempt stays open and retryable", %{loop: loop} do
      {project, server} = swap_drift_scenario()

      capture_log(fn -> for _ <- 1..10, do: :ok = Loop.reevaluate_all(loop) end)

      attempt = open_attempt(project.id, server.id)

      assert attempt, "backing off must not end or abandon the swap attempt"
      assert attempt.phase == :swap_start_new
      assert attempt.error =~ "restart_failed"
    end

    test "a NEW target resets the backoff immediately — a deploy never inherits it", %{
      loop: loop
    } do
      {project, server} = swap_drift_scenario()

      capture_log(fn -> for _ <- 1..10, do: :ok = Loop.reevaluate_all(loop) end)
      backed_off = swap_start_new_rows(project.id)

      # A new deploy lands while the previous target is backing off. The backoff
      # is keyed on the full decision inputs, so this is a DIFFERENT thing to try
      # and must dispatch on the very next tick — otherwise a bad deploy would
      # delay the good one that fixes it, which is the worst possible coupling.
      Application.put_env(:ops_center, :reconciler_actuator, OkActuator)
      bump_desired_version!(project, "art-newer")

      # Two ticks, not one: intent-first precedence (§5.1 #13 / B-013) abandons
      # the stale attempt on the first tick and starts the new swap on the next.
      # The point is that this takes TICKS, not the 5-minute backoff window.
      capture_log(fn -> for _ <- 1..2, do: :ok = Loop.reevaluate_all(loop) end)

      assert swap_start_new_rows(project.id) > backed_off,
             "a new desired_version must dispatch within a tick or two, not wait out the old backoff"

      assert open_attempt(project.id, server.id).target_version == "art-newer"
    end
  end

  describe "B-111 pre-dispatch SwapAttempt row" do
    setup do
      prev_mode = Application.get_env(:ops_center, :reconciler_mode)
      prev_actuator = Application.get_env(:ops_center, :reconciler_actuator)

      on_exit(fn ->
        restore_env(:reconciler_mode, prev_mode)
        restore_env(:reconciler_actuator, prev_actuator)
      end)

      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      :ok
    end

    test "a swap_start_new dispatch that returns {:error, _} leaves an OPEN attempt with the error",
         %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_actuator, RestartFailedActuator)

      {project, server} = swap_drift_scenario()

      :ok = Loop.reevaluate_all(loop)

      attempt = open_attempt(project.id, server.id)

      assert attempt, "a failed dispatch must leave an open SwapAttempt (B-111)"
      assert attempt.phase == :swap_start_new
      assert attempt.error =~ "restart_failed"
      assert attempt.target_version == "art-new"
      assert attempt.previous_version == "art-old"
    end

    test "a swap_start_new dispatch that exits also leaves the open attempt", %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_actuator, ExitActuator)

      {project, server} = swap_drift_scenario()

      capture_log(fn -> assert :ok = Loop.reevaluate_all(loop) end)

      attempt = open_attempt(project.id, server.id)

      assert attempt, "an exiting dispatch must leave an open SwapAttempt (B-111 / B-104)"
      assert attempt.phase == :swap_start_new
    end

    test "2026-06-07 replay: failed-but-actually-started swap converges through the gates on the SAME attempt",
         %{
           loop: loop
         } do
      # Tick 1: dispatch fails the way fusebox's liveness check did
      # (`beam.smp never appeared within 30s`) — but the VM is coming up.
      Application.put_env(:ops_center, :reconciler_actuator, RestartFailedActuator)

      {project, server} = swap_drift_scenario()

      :ok = Loop.reevaluate_all(loop)

      attempt = open_attempt(project.id, server.id)
      assert attempt.phase == :swap_start_new
      assert attempt.error =~ "restart_failed"

      # The VM came up seconds later: the Fusebox heartbeat flips
      # observed_version to the new hash. Pre-B-111 the next tick
      # declared :converged here — no health gate, no haproxy gate, no
      # drain, zero swap_attempts rows.
      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: server.id,
          vm_name: "b104-vm",
          observed_version: "art-new",
          observed_config_hash: "cfg-new",
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()

      # Subsequent ticks succeed (Noop actuator): the open row keeps the
      # decision phase-driven, so the swap re-enters at :swap_start_new
      # (idempotent — the VM is already running at that hash) and walks
      # the gates instead of skipping them.
      Application.delete_env(:ops_center, :reconciler_actuator)

      :ok = Loop.reevaluate_all(loop)
      assert open_attempt(project.id, server.id).phase == :swap_health_check_new

      :ok = Loop.reevaluate_all(loop)
      assert open_attempt(project.id, server.id).phase == :swap_wait_haproxy

      :ok = Loop.reevaluate_all(loop)
      attempt_in_drain = open_attempt(project.id, server.id)
      assert attempt_in_drain.phase == :swap_drain
      assert attempt_in_drain.id == attempt.id, "the swap must stay on the SAME attempt row"

      # Fast-forward the drain timer, then the reap ends the attempt.
      backdate_last_phase_at(attempt.id, 60)

      :ok = Loop.reevaluate_all(loop)

      assert is_nil(open_attempt(project.id, server.id))

      attempts =
        SwapAttempt
        |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id)
        |> Ash.read!(authorize?: false)

      assert [ended] = attempts
      assert ended.id == attempt.id
      assert ended.outcome == :converged
      assert ended.ended_at
    end
  end

  describe "2026-06-24 dead-VM-mid-swap self-heal (example_app_build OOM hard-down)" do
    setup do
      prev_mode = Application.get_env(:ops_center, :reconciler_mode)
      prev_actuator = Application.get_env(:ops_center, :reconciler_actuator)

      on_exit(fn ->
        restore_env(:reconciler_mode, prev_mode)
        restore_env(:reconciler_actuator, prev_actuator)
      end)

      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      :ok
    end

    test "a VM that dies mid-:swap_drain abandons the open attempt and recreates", %{loop: loop} do
      {project, server} = swap_drift_scenario()

      # Walk a normal swap to :swap_drain with the default actuator. The new VM
      # comes up at art-new (its heartbeat flips observed_version); the phase
      # machine advances on actuator success, so drive ticks until it reaches
      # :swap_drain rather than asserting an exact per-tick phase.
      :ok = Loop.reevaluate_all(loop)
      record_heartbeat(project, server, "art-new", :ok, DateTime.utc_now())

      drain = walk_to_swap_drain(loop, project, server)
      assert drain.phase == :swap_drain
      assert drain.target_version == "art-new"
      assert drain.previous_version == "art-old"

      # The VM dies mid-drain (OOM): replica goes :down with a stale heartbeat at
      # the NEW version. Pre-fix the evaluator continued :swap_drain forever
      # (target==desired so not intent_stale?, and the B-050 reap guard PRESERVES
      # the attempt), so the :down self-heal never ran — a hard-down that needed a
      # manual `end_open_attempt`. The fix abandons the dead attempt so the
      # self-heal recreates the VM.
      record_heartbeat(
        project,
        server,
        "art-new",
        :down,
        DateTime.shift(DateTime.utc_now(), minute: -2)
      )

      capture_log(fn -> assert :ok = Loop.reevaluate_all(loop) end)

      new = open_attempt(project.id, server.id)
      assert new, "the :down self-heal must open a fresh swap_start_new attempt"

      assert new.id != drain.id,
             "the dead attempt must not be reused — a fresh swap recreates the VM"

      # A fresh swap: it re-entered at swap_start_new (and a succeeding actuator
      # may have already advanced it one phase within the tick).
      assert new.phase in [:swap_start_new, :swap_health_check_new]

      ended =
        SwapAttempt
        |> Ash.Query.filter(id == ^drain.id)
        |> Ash.read_one!(authorize?: false)

      assert ended.outcome == :abandoned
      assert ended.ended_at
    end

    test "a healthy in-flight swap is NOT interrupted (fresh heartbeat → drain continues)",
         %{loop: loop} do
      {project, server} = swap_drift_scenario()

      :ok = Loop.reevaluate_all(loop)
      record_heartbeat(project, server, "art-new", :ok, DateTime.utc_now())
      drain = walk_to_swap_drain(loop, project, server)
      assert drain.phase == :swap_drain

      # Replica is :down but heartbeat is FRESH (e.g. a transient watchdog flip) —
      # the guard must NOT abandon: only a genuinely-dead VM (stale heartbeat) does.
      record_heartbeat(project, server, "art-new", :down, DateTime.utc_now())

      :ok = Loop.reevaluate_all(loop)

      still = open_attempt(project.id, server.id)
      assert still, "a fresh-heartbeat :down replica must keep its open attempt"
      assert still.id == drain.id, "the swap must stay on the same attempt"
    end
  end

  describe "B-151 rolling-deploy gate (both evaluation paths)" do
    setup do
      prev_mode = Application.get_env(:ops_center, :reconciler_mode)
      prev_actuator = Application.get_env(:ops_center, :reconciler_actuator)

      on_exit(fn ->
        restore_env(:reconciler_mode, prev_mode)
        restore_env(:reconciler_actuator, prev_actuator)
      end)

      # Authoritative + default Noop actuator: the first server's swap actually
      # opens a SwapAttempt, so the gate has real sibling state to read.
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.delete_env(:ops_center, :reconciler_actuator)
      :ok
    end

    test "periodic sweep: server2 gates to :await_rolling_peer once server1's swap opens", %{
      loop: loop
    } do
      {project, s1, s2} = two_server_drift_scenario()

      # A single periodic sweep evaluates [s1, s2] in order: s1 (index 0) is
      # never gated and dispatches its swap (Noop actuator → opens the
      # SwapAttempt synchronously); s2 then sees s1 mid-swap and gates.
      :ok = Loop.reevaluate_all(loop)

      assert open_attempt(project.id, s1.id), "server1 (first) should start its swap"
      assert latest_decision_atom(project.id, s2.id) == :await_rolling_peer
      assert is_nil(open_attempt(project.id, s2.id)), "server2 must NOT have opened a swap"
    end

    test "reactive {:reevaluate} for server2 gates while server1's swap is open (the 2026-06-11 hole)",
         %{loop: loop} do
      {project, s1, s2} = two_server_drift_scenario()

      # Open server1's swap via the reactive path (index 0 → never gated).
      send(loop, {:reevaluate, project.id, s1.id, "default"})
      _ = Loop.cache(loop)
      assert open_attempt(project.id, s1.id), "server1 swap should be open"

      # Now the reactive path for server2 — the path that pre-B-151 evaluated
      # ungated and let both replicas swap at once → empty be_ops_center → 503.
      send(loop, {:reevaluate, project.id, s2.id, "default"})
      _ = Loop.cache(loop)

      assert latest_decision_atom(project.id, s2.id) == :await_rolling_peer
      assert is_nil(open_attempt(project.id, s2.id)), "server2 must not start a concurrent swap"
    end

    test "B-988: a CONFIG-only change gates server2 too (apply_config restarts the VM)", %{
      loop: loop
    } do
      # The hole this closes. `:apply_config` has always been in
      # @gateable_decisions, but `peer_not_ready?` only compared VERSION — so on a
      # config change with NO new artifact, both replicas are already on the
      # desired version, nothing looks "not ready", the gate never fires, and both
      # VMs restart at once. apply_config is not a light edit: fusebox writes the
      # env file and restarts the guest.
      #
      # Live on 2026-08-07: apply_config completed on server5/default at 18:39:58
      # and server4/default at 18:40:14 — 16 s apart — while app.example.com served
      # 503 from 18:39:35 to 18:39:55.
      {project, s1, s2} = two_server_config_only_drift_scenario()

      :ok = Loop.reevaluate_all(loop)

      # server1 (index 0) is never gated and takes the apply_config.
      assert latest_decision_atom(project.id, s1.id) == :apply_config,
             "server1 (index 0) should apply its config change"

      # server2 must WAIT. Before B-988 this was :apply_config — both at once.
      assert latest_decision_atom(project.id, s2.id) == :await_rolling_peer,
             "server2 must not restart while server1 is still applying the same config change"
    end

    test "B-1615: a peer whose config hash already reads NEW but whose app has not come back still gates",
         %{
           loop: loop
         } do
      # The race B-988 did not close. apply_config writes the HOST env file first
      # (the pump's observed_config_hash source) and restarts the guest after, so
      # server1 reports the new hash with health :ok while its app is down. On
      # 2026-09-27 that let server2's apply_config go out 4 s later: both
      # ops_center replicas restarted together, ~30 s of 503.
      {project, s1, s2} = two_server_config_only_drift_scenario()
      now = DateTime.utc_now()

      s1_replica = replica!(project.id, s1.id)

      s1_replica
      |> Ash.Changeset.for_update(:update, %{observed_config_hash: "cfg-new"}, authorize?: false)
      |> Ash.update!()

      # server1 applied 5 s ago; its last APP heartbeat predates the apply.
      Repo.query!(
        "UPDATE replica_states SET last_apply_attempted_at = $1, app_last_heartbeat_at = $2 WHERE id = $3",
        [
          DateTime.shift(now, second: -5),
          DateTime.shift(now, second: -8),
          Ecto.UUID.dump!(s1_replica.id)
        ]
      )

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s2.id) == :await_rolling_peer,
             "server2 must wait until server1's app heartbeats after the apply"

      # server1's app is back (heartbeat well after the attempt) → server2 proceeds.
      Repo.query!(
        "UPDATE replica_states SET app_last_heartbeat_at = $1 WHERE id = $2",
        [DateTime.shift(now, second: 25), Ecto.UUID.dump!(s1_replica.id)]
      )

      :ok = Loop.reevaluate_all(loop)
      assert latest_decision_atom(project.id, s2.id) == :apply_config
    end

    test "B-1615: apply_unconfirmed?/2 — recent apply without a post-restart app heartbeat" do
      now = ~U[2026-09-27 18:53:40Z]
      attempt = ~U[2026-09-27 18:53:31Z]

      assert Loop.apply_unconfirmed?(
               %{
                 last_apply_attempted_at: attempt,
                 app_last_heartbeat_at: ~U[2026-09-27 18:53:25Z]
               },
               now
             )

      refute Loop.apply_unconfirmed?(
               %{
                 last_apply_attempted_at: attempt,
                 app_last_heartbeat_at: ~U[2026-09-27 18:54:00Z]
               },
               now
             )

      # no in-VM heartbeat at all (bare metal) → not judged by it
      refute Loop.apply_unconfirmed?(
               %{last_apply_attempted_at: attempt, app_last_heartbeat_at: nil},
               now
             )

      # past the confirm window → degrade to the old behaviour, never hold forever
      refute Loop.apply_unconfirmed?(
               %{
                 last_apply_attempted_at: attempt,
                 app_last_heartbeat_at: ~U[2026-09-27 18:50:00Z]
               },
               DateTime.shift(attempt, second: 301)
             )
    end

    test "server1 (index 0) is never gated even when server2 is not ready", %{loop: loop} do
      {project, s1, s2} = two_server_drift_scenario()

      # Make the LATER peer (server2) not-ready. The gate is asymmetric
      # (earlier-ordered only), so a deploy can always make forward progress on
      # the first server — otherwise a degraded peer would deadlock all deploys.
      set_replica_down(project.id, s2.id)

      send(loop, {:reevaluate, project.id, s1.id, "default"})
      _ = Loop.cache(loop)

      assert open_attempt(project.id, s1.id), "server1 must not be gated by a later peer"
    end

    test "B-229 #2: server2 gates BEFORE server1 even opens its swap (both idle on old version)",
         %{loop: loop} do
      {project, _s1, s2} = two_server_drift_scenario()

      # The pre-B-229 hole: with BOTH replicas idle+healthy on the OLD version,
      # the gate treated server1 as "ready" (it was still serving), so a reactive
      # reevaluate of server2 alone — the deploy path — started a SECOND
      # concurrent swap. Both new VMs then cold-booted at once and could empty
      # the backend on both HAProxy edges (2026-06-21 example_app 503). Now an
      # earlier peer still on the OLD version counts as "not ready", so server2
      # holds even though server1 has not opened its swap yet.
      send(loop, {:reevaluate, project.id, s2.id, "default"})
      _ = Loop.cache(loop)

      assert latest_decision_atom(project.id, s2.id) == :await_rolling_peer

      assert is_nil(open_attempt(project.id, s2.id)),
             "server2 must not swap while server1 is still on the old version"
    end

    test "B-229 #2: server2 ungates and swaps once server1 has converged to desired",
         %{loop: loop} do
      {project, s1, s2} = two_server_drift_scenario()

      # server1 reaches the target — a real heartbeat would report
      # observed_version == desired_version, healthy, no swap open.
      set_replica_version(project.id, s1.id, "art-new")

      send(loop, {:reevaluate, project.id, s2.id, "default"})
      _ = Loop.cache(loop)

      assert open_attempt(project.id, s2.id),
             "server2 should start its swap once the earlier peer is fully converged"
    end

    test "reap is HELD (:await_reap_safe) when reaping would strand a multi-server project", %{
      loop: loop
    } do
      {project, s1, s2} = two_server_drift_scenario()

      # Walk server1 to the drain→reap boundary while server2 serves (so the
      # walk is clean and server2 stays gated, not swapping).
      :ok = Loop.reevaluate_all(loop)
      :ok = Loop.reevaluate_all(loop)
      :ok = Loop.reevaluate_all(loop)
      attempt = open_attempt(project.id, s1.id)
      assert attempt.phase == :swap_drain
      backdate_last_phase_at(attempt.id, 60)

      # Now simulate the strand: server2 stops serving right at the reap moment.
      set_replica_down(project.id, s2.id)

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s1.id) == :await_reap_safe
      assert open_attempt(project.id, s1.id), "the old VM must NOT be reaped while no peer serves"
    end

    test "reap PROCEEDS when a peer is serving", %{loop: loop} do
      {project, s1, _s2} = two_server_drift_scenario()

      :ok = Loop.reevaluate_all(loop)
      :ok = Loop.reevaluate_all(loop)
      :ok = Loop.reevaluate_all(loop)
      attempt = open_attempt(project.id, s1.id)
      assert attempt.phase == :swap_drain
      backdate_last_phase_at(attempt.id, 60)

      # server2 stays :ok (serving the old version) — reaping server1's old VM
      # leaves the project served, so the guard must not block.
      :ok = Loop.reevaluate_all(loop)

      assert is_nil(open_attempt(project.id, s1.id)), "reap should proceed when the peer serves"
    end

    test "single-server project is EXEMPT — reap is never held (no redundancy to preserve)", %{
      loop: loop
    } do
      {project, server} = swap_drift_scenario()
      # swap_drift_scenario uses authoritative mode set by this describe's setup.

      :ok = Loop.reevaluate_all(loop)
      :ok = Loop.reevaluate_all(loop)
      :ok = Loop.reevaluate_all(loop)
      attempt = open_attempt(project.id, server.id)
      assert attempt.phase == :swap_drain
      backdate_last_phase_at(attempt.id, 60)

      # Even though this is the only replica, the reap proceeds — a single-server
      # project has no peer to preserve and must not deadlock.
      :ok = Loop.reevaluate_all(loop)

      assert is_nil(open_attempt(project.id, server.id)),
             "single-server reap must not be held by the strand guard"
    end
  end

  describe "B-359 HAProxy-truth swing/reap gate" do
    setup do
      prev_mode = Application.get_env(:ops_center, :reconciler_mode)
      prev_actuator = Application.get_env(:ops_center, :reconciler_actuator)
      prev_override = Application.get_env(:ops_center, :reconciler_haproxy_up_override)

      on_exit(fn ->
        restore_env(:reconciler_mode, prev_mode)
        restore_env(:reconciler_actuator, prev_actuator)
        restore_env(:reconciler_haproxy_up_override, prev_override)
      end)

      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.delete_env(:ops_center, :reconciler_actuator)
      :ok
    end

    test "swing is HELD (:await_peer_serving) when no peer is UP in HAProxy, even though peer heartbeat is :ok",
         %{loop: loop} do
      {project, s4, _s5} = serverN_drift_scenario()

      # Walk server4 (index 0, never rolling-gated) to the swap_wait_haproxy phase.
      # No swing decision happens during the walk, so the HAProxy signal is unused
      # here (no RPC); the swing decision is the NEXT evaluation.
      drive_to_phase(loop, project.id, s4.id, :swap_wait_haproxy)

      # HAProxy now reports only s4 itself UP — the peer s5 backend is Layer4-down
      # while its replica heartbeat is still :ok (the 2026-06-22 exampleapp trap).
      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{project.slug => ["s4"]})
      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s4.id) == :await_peer_serving

      assert open_attempt(project.id, s4.id).phase == :swap_wait_haproxy,
             "must NOT swing the backend to the new VM while no peer serves"
    end

    test "swing PROCEEDS when a peer is UP in HAProxy", %{loop: loop} do
      {project, s4, _s5} = serverN_drift_scenario()
      drive_to_phase(loop, project.id, s4.id, :swap_wait_haproxy)

      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        project.slug => ["s4", "s5"]
      })

      :ok = Loop.reevaluate_all(loop)

      attempt = open_attempt(project.id, s4.id)

      assert is_nil(attempt) or attempt.phase != :swap_wait_haproxy,
             "swing should advance past swap_wait_haproxy when a peer serves"
    end

    test "reap is HELD when the peer is heartbeat-:ok but HAProxy-DOWN (B-359 backstop)", %{
      loop: loop
    } do
      {project, s4, _s5} = serverN_drift_scenario()
      drive_to_phase(loop, project.id, s4.id, :swap_drain)
      attempt = open_attempt(project.id, s4.id)
      backdate_last_phase_at(attempt.id, 60)

      # Peer s5 heartbeat is still :ok, but HAProxy shows only s4 UP — the exact
      # signal mismatch that let the old heartbeat-only reap guard strand the
      # project. The reap must hold now.
      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{project.slug => ["s4"]})
      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s4.id) == :await_reap_safe

      assert open_attempt(project.id, s4.id),
             "old VM must not be reaped when the peer is HAProxy-down"
    end
  end

  describe "B-396 per-placement pin" do
    test "a placement pin overrides the project-wide intent — the replica converges on its OWN version",
         %{loop: loop} do
      project = Factory.create!(:project, %{slug: "b396-#{int()}"})
      server = Factory.create!(:server, %{name: "b396-srv-#{int()}"})

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_version: "art-new",
          desired_config_hash: "cfg-x",
          replica_servers: [server.name]
        },
        authorize?: false
      )
      |> Ash.create!()

      # Both versions are ready artifacts so the effective-pin lookup resolves.
      for hash <- ["art-new", "art-old"] do
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: hash,
            status: :ready,
            present_on_servers: [server.name]
          },
          authorize?: false
        )
        |> Ash.create!()
      end

      # The replica runs the OLD version. The PROJECT-WIDE intent wants art-new,
      # so WITHOUT a placement the Loop would decide :swap_start_new (drift).
      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: server.id,
          vm_name: "b396-vm",
          observed_version: "art-old",
          observed_config_hash: "cfg-x",
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()

      # Pin THIS placement to art-old (the per-placement pin holding while the
      # project-wide intent rolls forward). B-410: the pin resolves by
      # placement_name, so the placement must carry the SAME name as the replica
      # / desired-set unit being evaluated — here the rolling "default" placement
      # (replica_servers → "default"; the replica's placement_name defaults to
      # "default"). A genuinely co-located named pair (web + ingest on one host,
      # two distinct decisions) needs ReconcilerDecision keyed by placement_name
      # too — that lands with the /drift re-key (Slice 4).
      Placement.upsert!(
        %{
          project_id: project.id,
          server_name: server.name,
          name: "default",
          desired_version: "art-old",
          version_pinned: true
        },
        authorize?: false
      )

      :ok = Loop.reevaluate_all(loop)

      # The placement pin makes observed == effective desired → converged, NOT a swap.
      assert latest_decision_atom(project.id, server.id) == :converged

      {:ok, d} = ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)

      assert d.desired_version == "art-old",
             "persisted desired_version must reflect the placement pin"
    end

    test "a mirroring placement (no pin) leaves the decision byte-identical — drift still swaps",
         %{loop: loop} do
      {project, server} = swap_drift_scenario()

      # A placement that pins nothing → effective intent == raw intent → same
      # decision and same persisted desired_version as with no placement at all.
      Placement.upsert!(
        %{project_id: project.id, server_name: server.name, name: "web", version_pinned: false},
        authorize?: false
      )

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, server.id) == :swap_start_new

      {:ok, d} = ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)
      assert d.desired_version == "art-new"
    end
  end

  describe "B-410 co-location: two placements on one host decide independently" do
    test "web (rolling) and ingest (pinned) on the same server produce distinct decisions",
         %{loop: loop} do
      server = Factory.create!(:server, %{name: "b410-srv-#{int()}"})

      # A composition with TWO role-specs on the SAME host — the B-397 cutover
      # shape (web + ingest co-resident on server4).
      project =
        Factory.create!(:project, %{
          slug: "b410-#{int()}",
          # B-409: the composition only drives placements once materialization is
          # switched on (the cutover flag).
          config: %{"placement_materialization" => true},
          composition: [
            %{"name" => "web", "role" => "web", "servers" => [server.name]},
            %{
              "name" => "ingest",
              "role" => "ingest",
              "servers" => [server.name],
              "version_pinned" => true,
              "desired_version" => "art-old"
            }
          ]
        })

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_version: "art-new",
          desired_config_hash: "cfg-x",
          replica_servers: [server.name]
        },
        authorize?: false
      )
      |> Ash.create!()

      for hash <- ["art-new", "art-old"] do
        BuildArtifact
        |> Ash.Changeset.for_create(
          :create,
          %{
            project_id: project.id,
            artifact_hash: hash,
            status: :ready,
            present_on_servers: [server.name]
          },
          authorize?: false
        )
        |> Ash.create!()
      end

      # Materialize the placements: the composition feeds the desired-set
      # enumeration; the Placement rows feed per-placement pin resolution.
      Placement.upsert!(
        %{project_id: project.id, server_name: server.name, name: "web", version_pinned: false},
        authorize?: false
      )

      Placement.upsert!(
        %{
          project_id: project.id,
          server_name: server.name,
          name: "ingest",
          desired_version: "art-old",
          version_pinned: true
        },
        authorize?: false
      )

      # Two co-located VMs on ONE host, both currently running art-old.
      for placement <- ["web", "ingest"] do
        ReplicaState
        |> Ash.Changeset.for_create(
          :record_heartbeat,
          %{
            project_id: project.id,
            server_id: server.id,
            placement_name: placement,
            vm_name: "b410-vm-#{placement}",
            observed_version: "art-old",
            observed_config_hash: "cfg-x",
            app_last_heartbeat_at: DateTime.utc_now(),
            health: :ok,
            last_heartbeat_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!()
      end

      :ok = Loop.reevaluate_all(loop)

      # ingest is pinned to art-old and runs art-old → converged.
      {:ok, ingest_d} =
        ReconcilerDecision.latest_for_placement(project.id, server.id, "ingest", authorize?: false)

      assert ingest_d.decision == :converged,
             "the pinned ingest placement should converge on its own version"

      # web rolls to art-new but runs art-old → a swap (drift), NOT converged —
      # proving the two co-located placements decide independently.
      {:ok, web_d} =
        ReconcilerDecision.latest_for_placement(project.id, server.id, "web", authorize?: false)

      assert web_d.decision == :swap_start_new
      assert web_d.desired_version == "art-new"
    end
  end

  describe "B-396 :unplace (placement removal — decision + guard, not yet actuated)" do
    setup do
      prev_mode = Application.get_env(:ops_center, :reconciler_mode)
      prev_actuator = Application.get_env(:ops_center, :reconciler_actuator)

      on_exit(fn ->
        restore_env(:reconciler_mode, prev_mode)
        restore_env(:reconciler_actuator, prev_actuator)
      end)

      # Authoritative + default Noop actuator: proves :unplace is NOT actuated
      # even when the control plane is authoritative (it is deliberately not an
      # actuator action in this slice — visibility before action, §1.6).
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.delete_env(:ops_center, :reconciler_actuator)
      :ok
    end

    test "a replica dropped from replica_servers decides :unplace and does NOT actuate", %{
      loop: loop
    } do
      {project, s1, s2} = two_server_converged_scenario()

      # Drop s2 from the desired set; s1 (still desired) keeps serving.
      set_replica_servers(project.id, [s1.name])

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s2.id) == :unplace
      # s1 is still desired + converged.
      assert latest_decision_atom(project.id, s1.id) == :converged

      # :unplace is not a swap and the actuator was not invoked.
      assert is_nil(open_attempt(project.id, s2.id)), "unplace must not open a swap"
      {:ok, d} = ReconcilerDecision.latest_for(project.id, s2.id, authorize?: false)
      assert d.actuator_outcome == :not_attempted
    end

    test "holds :await_unplace_safe when no desired-set replica is serving", %{loop: loop} do
      {project, s1, s2} = two_server_converged_scenario()

      # Desired set becomes [s1], but s1 is down → nothing in the desired set
      # serves, so tearing down s2 would strand the project.
      set_replica_servers(project.id, [s1.name])
      set_replica_down(project.id, s1.id)

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s2.id) == :await_unplace_safe
      assert is_nil(open_attempt(project.id, s2.id))
    end

    test "B-410: holds :await_unplace_safe when the only desired-set peer is healthy but NOT HTTP-serving",
         %{loop: loop} do
      {project, s1, s2} = two_server_converged_scenario()

      prev_override = Application.get_env(:ops_center, :reconciler_haproxy_up_override)
      on_exit(fn -> restore_env(:reconciler_haproxy_up_override, prev_override) end)

      # Desired set becomes [s1]; s1 is health-:ok BUT its HAProxy backend is down
      # (be_<slug> UP set is empty). Pre-B-410 the health-only serving check
      # counted s1 as serving and allowed the unplace; the HTTP-aware check
      # (health AND HAProxy-UP) holds, because a healthy-but-not-routed peer is
      # not actually serving the project's HTTP traffic.
      set_replica_servers(project.id, [s1.name])
      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{project.slug => []})

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s2.id) == :await_unplace_safe
      assert is_nil(open_attempt(project.id, s2.id))
    end

    test "a project with no HTTP backend unplaces once its desired replica is healthy (build_agent, 2026-10-10)",
         %{loop: loop} do
      {project, s1, s2} = two_server_converged_scenario()

      prev_override = Application.get_env(:ops_center, :reconciler_haproxy_up_override)
      on_exit(fn -> restore_env(:reconciler_haproxy_up_override, prev_override) end)

      project
      |> Ash.Changeset.for_update(:update, %{health_check_strategy: :heartbeat})
      |> Ash.update!(authorize?: false)

      # It never has a be_<slug> UP entry — that must not read as "not serving".
      set_replica_servers(project.id, [s1.name])
      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{project.slug => []})

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s2.id) == :unplace
    end

    test "decommission (replica_servers emptied) allows :unplace for every replica", %{loop: loop} do
      {project, s1, s2} = two_server_converged_scenario()

      # Operator emptied the desired set — taking the last VM down IS the goal.
      # Also proves the periodic sweep evaluates leftover-replica servers (neither
      # s1 nor s2 is in replica_servers anymore).
      set_replica_servers(project.id, [])

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s1.id) == :unplace
      assert latest_decision_atom(project.id, s2.id) == :unplace
    end
  end

  describe "B-396 step 2b :unplace drain gate + flag-gated actuation" do
    setup do
      prev_mode = Application.get_env(:ops_center, :reconciler_mode)
      prev_actuator = Application.get_env(:ops_center, :reconciler_actuator)
      prev_unplace = Application.get_env(:ops_center, :placement_unplace_mode)
      prev_override = Application.get_env(:ops_center, :reconciler_haproxy_up_override)

      on_exit(fn ->
        restore_env(:reconciler_mode, prev_mode)
        restore_env(:reconciler_actuator, prev_actuator)
        restore_env(:placement_unplace_mode, prev_unplace)
        restore_env(:reconciler_haproxy_up_override, prev_override)
      end)

      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.delete_env(:ops_center, :reconciler_actuator)
      :ok
    end

    test "holds :unplace_drain while the off-set backend is still UP in HAProxy", %{loop: loop} do
      {project, s4, s5} = serverN_converged_scenario()
      set_replica_servers(project.id, [s5.name])

      # HAProxy still shows s4 UP → the backend has not drained yet.
      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        project.slug => ["s4", "s5"]
      })

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s4.id) == :unplace_drain
      assert replica_row(project.id, s4.id), "must not stop the VM while it is still routed"
    end

    test "advances to :unplace once HAProxy shows the backend drained (flag off → not actuated)",
         %{loop: loop} do
      {project, s4, s5} = serverN_converged_scenario()
      set_replica_servers(project.id, [s5.name])

      # s4 no longer UP → drained. placement_unplace_mode defaults :shadow.
      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{project.slug => ["s5"]})

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s4.id) == :unplace
      {:ok, d} = ReconcilerDecision.latest_for(project.id, s4.id, authorize?: false)
      assert d.actuator_outcome == :not_attempted, "unplace must stay inert while the flag is off"
      assert replica_row(project.id, s4.id)
    end

    test "placement_unplace_mode :authoritative stops the VM and deletes the replica row", %{
      loop: loop
    } do
      Application.put_env(:ops_center, :placement_unplace_mode, :authoritative)

      {project, s4, s5} = serverN_converged_scenario()
      set_replica_servers(project.id, [s5.name])
      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{project.slug => ["s5"]})

      :ok = Loop.reevaluate_all(loop)

      {:ok, d} = ReconcilerDecision.latest_for(project.id, s4.id, authorize?: false)
      assert d.decision == :unplace
      assert d.actuator_outcome == :ok, "Noop swap_reap → :ok (stop_vm dispatched)"
      # terminal cleanup: the stopped replica's row is gone, so the next tick
      # sees a cold pair (:await_heartbeat), not :unplace forever.
      assert is_nil(replica_row(project.id, s4.id))
      # the desired-set peer keeps serving.
      assert latest_decision_atom(project.id, s5.id) == :converged
    end
  end

  describe "B-396 step d: composition contributes to the desired server set" do
    test "a composition server not in replica_servers is PLACED by the periodic sweep", %{
      loop: loop
    } do
      s1 = Factory.create!(:server, %{name: "b396d-s1-#{int()}"})
      s6 = Factory.create!(:server, %{name: "b396d-s6-#{int()}"})

      project =
        Factory.create!(:project, %{
          slug: "b396d-#{int()}",
          # B-409: composition drives placements only with materialization on.
          config: %{"placement_materialization" => true},
          composition: [%{"name" => "build", "role" => "build", "servers" => [s6.name]}]
        })

      set_replica_servers(project.id, [s1.name])

      BuildArtifact
      |> Ash.Changeset.for_create(
        :create,
        %{
          project_id: project.id,
          artifact_hash: "art-new",
          status: :ready,
          present_on_servers: [s1.name, s6.name]
        },
        authorize?: false
      )
      |> Ash.create!()

      # s1 converged; s6 has no replica yet (the composition wants a VM there).
      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: s1.id,
          vm_name: "b396d-vm-s1",
          observed_version: "art-new",
          observed_config_hash: "cfg-new",
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()

      :ok = Loop.reevaluate_all(loop)

      # The sweep evaluated s6 (a composition server) even though it is not in
      # replica_servers and has no ReplicaState → cold-start places it.
      assert latest_decision_atom(project.id, s6.id) == :swap_start_new
      assert latest_decision_atom(project.id, s1.id) == :converged
    end

    test "a live replica on a composition server is NOT unplaced", %{loop: loop} do
      s1 = Factory.create!(:server, %{name: "b396d2-s1-#{int()}"})
      s6 = Factory.create!(:server, %{name: "b396d2-s6-#{int()}"})

      project =
        Factory.create!(:project, %{
          slug: "b396d2-#{int()}",
          config: %{"placement_materialization" => true},
          composition: [%{"name" => "build", "role" => "build", "servers" => [s6.name]}]
        })

      set_replica_servers(project.id, [s1.name])

      BuildArtifact
      |> Ash.Changeset.for_create(
        :create,
        %{
          project_id: project.id,
          artifact_hash: "art-new",
          status: :ready,
          present_on_servers: [s1.name, s6.name]
        },
        authorize?: false
      )
      |> Ash.create!()

      # B-410/B-397: the s6 replica reports its DECLARED placement ("build"); s1
      # runs the rolling "default". Both are desired → neither is unplaced.
      for {s, pname} <- [{s1, "default"}, {s6, "build"}] do
        ReplicaState
        |> Ash.Changeset.for_create(
          :record_heartbeat,
          %{
            project_id: project.id,
            server_id: s.id,
            placement_name: pname,
            vm_name: "b396d2-vm-#{s.name}",
            observed_version: "art-new",
            observed_config_hash: "cfg-new",
            app_last_heartbeat_at: DateTime.utc_now(),
            health: :ok,
            last_heartbeat_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!()
      end

      :ok = Loop.reevaluate_all(loop)

      # s6 runs the DECLARED "build" placement → desired → not unplaced.
      assert latest_decision_atom(project.id, s6.id) == :converged
    end
  end

  # B-978: `recreate_app_dead` could not tell "the app is dead" from "I cannot
  # hear the app". fusebox posts every host's telemetry AND every VM's heartbeat
  # through that host's own `be_ops_center` backend, so one dead backend silences
  # the whole host — and the control plane read that silence as six dead
  # applications and stopped all of them in twenty seconds (2026-08-07; same loop
  # 2026-06-25 and 2026-06-29).
  describe "B-978 reporting-path gate — absent heartbeat is :unknown, not :dead" do
    setup do
      prev = %{
        mode: Application.get_env(:ops_center, :reconciler_mode),
        actuator: Application.get_env(:ops_center, :reconciler_actuator),
        override: Application.get_env(:ops_center, :reconciler_haproxy_up_override),
        breaker: Application.get_env(:ops_center, :recreate_breaker)
      }

      on_exit(fn ->
        restore_env(:reconciler_mode, prev.mode)
        restore_env(:reconciler_actuator, prev.actuator)
        restore_env(:reconciler_haproxy_up_override, prev.override)
        restore_env(:recreate_breaker, prev.breaker)
      end)

      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.delete_env(:ops_center, :reconciler_actuator)
      # Isolate this gate from the breaker (exercised in its own describe).
      Application.put_env(:ops_center, :recreate_breaker, false)
      :ok
    end

    test "THE CASCADE: reporting edge dead + app actually healthy ⇒ no recreate is dispatched", %{
      loop: loop
    } do
      # The 2026-08-07 shape, reproduced: `blog` on server5 is fine, but server5's
      # `be_ops_center` has zero healthy backends, so its heartbeat never reaches
      # the control plane and its app clock goes stale. Pre-B-978 this read as
      # :dead and stopped the VM.
      {project, _s4, s5} = app_dead_scenario()

      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        # The project's own edge is fine — nothing about the APP is wrong.
        project.slug => ["s4", "s5"],
        # The reporting channel is not.
        "ops_center" => []
      })

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s5.id) == :await_reporting_path

      {:ok, d} = ReconcilerDecision.latest_for(project.id, s5.id, authorize?: false)
      assert d.actuator_outcome == :not_attempted, "must not stop a VM it cannot hear"
      assert d.reason =~ "B-978"
      assert replica_row(project.id, s5.id), "the healthy VM must still be there"
    end

    test "reporting edge healthy ⇒ a genuinely dead app IS still recreated", %{loop: loop} do
      # The control: B-978 must not disable the self-heal it is guarding. One
      # dead app while the host can still report is exactly what recreate_app_dead
      # exists for (B-337), and the 2026-07-09 incident is what happens when it
      # stops firing.
      {project, _s4, s5} = app_dead_scenario()

      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        project.slug => ["s4"],
        "ops_center" => ["s4", "s5"]
      })

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s5.id) == :recreate_app_dead
    end

    test "an UNREADABLE reporting edge fails OPEN — server6/server7 run no HAProxy at all", %{
      loop: loop
    } do
      # Checked against production 2026-08-07: `show stat` on server6 and server7
      # returns {:socket_connect_failed, :enoent} — they have no HAProxy. Holding
      # on :unknown would disable app-dead recovery on them FOREVER, including
      # the host that runs example_app build + parse (the 2026-07-09 shape). A host
      # with no local edge has none of the coupling this gate exists to break.
      # The per-host breaker, which reads no HAProxy at all, is their backstop.
      {project, _s4, s5} = app_dead_scenario()

      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        project.slug => ["s4"],
        "ops_center" => :unknown
      })

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s5.id) == :recreate_app_dead
    end

    test "the gate has a runtime kill switch", %{loop: loop} do
      prev = Application.get_env(:ops_center, :recreate_reporting_path_gate)
      on_exit(fn -> restore_env(:recreate_reporting_path_gate, prev) end)
      Application.put_env(:ops_center, :recreate_reporting_path_gate, false)

      {project, _s4, s5} = app_dead_scenario()

      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        project.slug => ["s4"],
        "ops_center" => []
      })

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s5.id) == :recreate_app_dead
    end
  end

  # B-978 defence in depth. Independent of any root cause: the three occurrences
  # had three different triggers and this bound would have contained all of them.
  # Note the existing `pg_try_advisory_xact_lock` in `invoke_actuator/2` does NOT
  # cover this — it is keyed per (project, server, placement), so it constrains
  # one placement's dispatches and nothing about a fan-out across six projects.
  describe "B-978 per-host recreate circuit breaker" do
    setup do
      prev = %{
        mode: Application.get_env(:ops_center, :reconciler_mode),
        actuator: Application.get_env(:ops_center, :reconciler_actuator),
        override: Application.get_env(:ops_center, :reconciler_haproxy_up_override),
        max: Application.get_env(:ops_center, :recreate_breaker_max)
      }

      on_exit(fn ->
        restore_env(:reconciler_mode, prev.mode)
        restore_env(:reconciler_actuator, prev.actuator)
        restore_env(:reconciler_haproxy_up_override, prev.override)
        restore_env(:recreate_breaker_max, prev.max)
      end)

      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.delete_env(:ops_center, :reconciler_actuator)
      :ok
    end

    test "N+1 recreates on one host inside the window ⇒ blocked and logged loudly", %{loop: loop} do
      {project, _s4, s5} = app_dead_scenario()

      # The reporting path is healthy — this hold is the breaker's alone.
      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        project.slug => ["s4"],
        "ops_center" => ["s4", "s5"]
      })

      cap = Application.get_env(:ops_center, :recreate_breaker_max, 3)

      # The host has already had `cap` VMs stopped by the self-heal — across
      # DIFFERENT projects, which is what makes this a host-level fault and what
      # the per-placement advisory lock cannot see.
      for _ <- 1..cap, do: record_prior_recreate(s5.id)

      log =
        capture_log(fn ->
          :ok = Loop.reevaluate_all(loop)
        end)

      assert latest_decision_atom(project.id, s5.id) == :await_recreate_breaker
      assert log =~ "recreate circuit breaker OPEN"

      {:ok, d} = ReconcilerDecision.latest_for(project.id, s5.id, authorize?: false)
      assert d.actuator_outcome == :not_attempted
      assert replica_row(project.id, s5.id)
    end

    test "under the cap the recreate still proceeds — a bound, never a stop", %{loop: loop} do
      {project, _s4, s5} = app_dead_scenario()

      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        project.slug => ["s4"],
        "ops_center" => ["s4", "s5"]
      })

      cap = Application.get_env(:ops_center, :recreate_breaker_max, 3)
      for _ <- 1..(cap - 1), do: record_prior_recreate(s5.id)

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s5.id) == :recreate_app_dead
    end

    test "recreates on a DIFFERENT host do not count — the breaker is per host", %{loop: loop} do
      {project, s4, s5} = app_dead_scenario()

      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        project.slug => ["s4"],
        "ops_center" => ["s4", "s5"]
      })

      cap = Application.get_env(:ops_center, :recreate_breaker_max, 3)
      for _ <- 1..(cap + 2), do: record_prior_recreate(s4.id)

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s5.id) == :recreate_app_dead
    end

    test "shadow rows never count — a decision that stopped nothing is not a storm", %{loop: loop} do
      {project, _s4, s5} = app_dead_scenario()

      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        project.slug => ["s4"],
        "ops_center" => ["s4", "s5"]
      })

      cap = Application.get_env(:ops_center, :recreate_breaker_max, 3)
      for _ <- 1..(cap + 2), do: record_prior_recreate(s5.id, :not_attempted)

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s5.id) == :recreate_app_dead
    end

    test "recreates older than the window have aged out — the breaker re-closes itself", %{
      loop: loop
    } do
      {project, _s4, s5} = app_dead_scenario()

      Application.put_env(:ops_center, :reconciler_haproxy_up_override, %{
        project.slug => ["s4"],
        "ops_center" => ["s4", "s5"]
      })

      cap = Application.get_env(:ops_center, :recreate_breaker_max, 3)
      for _ <- 1..(cap + 2), do: record_prior_recreate(s5.id, :ok, 4000)

      :ok = Loop.reevaluate_all(loop)

      assert latest_decision_atom(project.id, s5.id) == :recreate_app_dead
    end
  end

  # A VM-strategy project on server4/server5 (names so Topology.index → HAProxy
  # labels s4/s5 resolve). Both replicas are version+config+pump converged; the
  # server5 replica's IN-VM app clock is stale past the B-337 recreate threshold
  # while its PUMP heartbeat stays fresh — "kernel up, app silent", the exact
  # state the self-heal acts on and the exact state a severed reporting path
  # manufactures for every VM on a host.
  defp app_dead_scenario do
    project = Factory.create!(:project, %{slug: "b978-#{int()}"})
    s4 = Factory.create!(:server, %{name: "server4"})
    s5 = Factory.create!(:server, %{name: "server5"})

    set_replica_servers(project.id, [s4.name, s5.name])

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        artifact_hash: "art-new",
        status: :ready,
        present_on_servers: [s4.name, s5.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    now = DateTime.utc_now()

    for {s, app_beat} <- [{s4, now}, {s5, DateTime.shift(now, minute: -15)}] do
      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: s.id,
          vm_name: "b978-vm-#{s.name}",
          observed_version: "art-new",
          observed_config_hash: "cfg-new",
          # The host pump is FRESH on both — the node is demonstrably up. Only
          # the in-VM app clock has lapsed on s5.
          last_heartbeat_at: now,
          app_last_heartbeat_at: app_beat,
          health: :ok
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    {project, s4, s5}
  end

  # A previously-dispatched recreate on a host, as the breaker counts them: any
  # project, any placement — the fan-out the per-placement advisory lock misses.
  defp record_prior_recreate(server_id, outcome \\ :ok, age_seconds \\ 30) do
    other = Factory.create!(:project, %{slug: "b978-prior-#{int()}"})

    {:ok, row} =
      ReconcilerDecision.record(
        %{
          project_id: other.id,
          server_id: server_id,
          decision: :recreate_app_dead,
          reason: "prior recreate (test fixture)",
          shadow: false,
          actuator_outcome: outcome
        },
        authorize?: false
      )

    backdate_decision(row.id, age_seconds)
  end

  defp backdate_decision(id, age_seconds) do
    import Ecto.Query

    {1, _} =
      Repo.update_all(
        from(d in "reconciler_decisions", where: d.id == type(^id, Ecto.UUID)),
        set: [inserted_at: DateTime.shift(DateTime.utc_now(), second: -age_seconds)]
      )

    :ok
  end

  defp replica_row(project_id, server_id) do
    ReplicaState
    |> Ash.Query.filter(project_id == ^project_id and server_id == ^server_id)
    |> Ash.read_one!(authorize?: false)
  end

  # Two CONVERGED replicas on server4/server5 (names so Topology.index → HAProxy
  # labels s4/s5 resolve for the drain gate). For the step-2b :unplace tests.
  defp serverN_converged_scenario do
    project = Factory.create!(:project, %{slug: "b396u2-#{int()}"})
    s4 = Factory.create!(:server, %{name: "server4"})
    s5 = Factory.create!(:server, %{name: "server5"})

    set_replica_servers(project.id, [s4.name, s5.name])

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        artifact_hash: "art-new",
        status: :ready,
        present_on_servers: [s4.name, s5.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    for s <- [s4, s5] do
      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: s.id,
          vm_name: "b396u2-vm-#{s.name}",
          observed_version: "art-new",
          observed_config_hash: "cfg-new",
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    {project, s4, s5}
  end

  # Two-server VM project, both replicas CONVERGED on art-new (healthy, fresh),
  # no swaps open. `replica_servers` order is [s1, s2]. For the :unplace tests.
  defp two_server_converged_scenario do
    project = Factory.create!(:project, %{slug: "b396u-#{int()}"})
    s1 = Factory.create!(:server, %{name: "b396u-s1-#{int()}"})
    s2 = Factory.create!(:server, %{name: "b396u-s2-#{int()}"})

    set_replica_servers(project.id, [s1.name, s2.name])

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        artifact_hash: "art-new",
        status: :ready,
        present_on_servers: [s1.name, s2.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    for s <- [s1, s2] do
      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: s.id,
          vm_name: "b396u-vm-#{s.name}",
          observed_version: "art-new",
          observed_config_hash: "cfg-new",
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    {project, s1, s2}
  end

  defp set_replica_servers(project_id, servers) do
    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{
        project_id: project_id,
        desired_version: "art-new",
        desired_config_hash: "cfg-new",
        replica_servers: servers
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  # Two-server VM project, both replicas observed on the OLD version (both want
  # to swap), both healthy, no swaps open. `replica_servers` order is [s1, s2].
  # B-988: both replicas already on the desired VERSION, both behind on CONFIG.
  # This is the shape a plain config edit produces (no new artifact), and the
  # shape `peer_not_ready?` used to be blind to.
  defp two_server_config_only_drift_scenario do
    project = Factory.create!(:project, %{slug: "b988-#{int()}"})
    s1 = Factory.create!(:server, %{name: "b988-s1-#{int()}"})
    s2 = Factory.create!(:server, %{name: "b988-s2-#{int()}"})

    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{
        project_id: project.id,
        desired_version: "art-same",
        desired_config_hash: "cfg-new",
        replica_servers: [s1.name, s2.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        artifact_hash: "art-same",
        status: :ready,
        present_on_servers: [s1.name, s2.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    for s <- [s1, s2] do
      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: s.id,
          vm_name: "b988-vm-#{s.name}",
          # version MATCHES desired — only the config is behind.
          observed_version: "art-same",
          observed_config_hash: "cfg-old",
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    {project, s1, s2}
  end

  defp two_server_drift_scenario do
    project = Factory.create!(:project, %{slug: "b151-#{int()}"})
    s1 = Factory.create!(:server, %{name: "b151-s1-#{int()}"})
    s2 = Factory.create!(:server, %{name: "b151-s2-#{int()}"})

    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{
        project_id: project.id,
        desired_version: "art-new",
        desired_config_hash: "cfg-new",
        replica_servers: [s1.name, s2.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        artifact_hash: "art-new",
        status: :ready,
        present_on_servers: [s1.name, s2.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    for s <- [s1, s2] do
      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: s.id,
          vm_name: "b151-vm-#{s.name}",
          observed_version: "art-old",
          observed_config_hash: "cfg-old",
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    {project, s1, s2}
  end

  # Like two_server_drift_scenario, but the servers are named `server4`/`server5`
  # so `Topology.index` resolves them to HAProxy labels `s4`/`s5` — needed to
  # exercise the B-359 HAProxy-truth gate, which matches server → label.
  defp serverN_drift_scenario do
    project = Factory.create!(:project, %{slug: "b359-#{int()}"})
    s4 = Factory.create!(:server, %{name: "server4"})
    s5 = Factory.create!(:server, %{name: "server5"})

    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{
        project_id: project.id,
        desired_version: "art-new",
        desired_config_hash: "cfg-new",
        replica_servers: [s4.name, s5.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        artifact_hash: "art-new",
        status: :ready,
        present_on_servers: [s4.name, s5.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    for s <- [s4, s5] do
      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: s.id,
          vm_name: "b359-vm-#{s.name}",
          observed_version: "art-old",
          observed_config_hash: "cfg-old",
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()
    end

    {project, s4, s5}
  end

  # Reevaluate until `server`'s open swap reaches `target_phase` (bounded). No
  # swing/reap gate decision occurs before the target here, so the HAProxy signal
  # is untouched during the walk.
  defp drive_to_phase(loop, project_id, server_id, target_phase) do
    Enum.reduce_while(1..10, nil, fn _i, _acc ->
      :ok = Loop.reevaluate_all(loop)

      case open_attempt(project_id, server_id) do
        %{phase: ^target_phase} = attempt -> {:halt, attempt}
        _ -> {:cont, nil}
      end
    end)
  end

  # Mark a replica :down via a heartbeat — the simplest "peer not ready" the
  # rolling gate recognises (peer_not_ready?/2 fires on health != :ok OR open swap).
  defp set_replica_down(project_id, server_id) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project_id,
        server_id: server_id,
        vm_name: "b151-down",
        health: :down,
        last_heartbeat_at: DateTime.utc_now()
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  # Set a replica's observed version via a (healthy, fresh) heartbeat — the
  # "earlier peer has fully converged to desired" state the strict cross-host
  # gate (B-229 #2) requires before a later peer may start its own swap.
  defp set_replica_version(project_id, server_id, version) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project_id,
        server_id: server_id,
        vm_name: "b151-vm-conv-#{server_id}",
        observed_version: version,
        observed_config_hash: "cfg-new",
        app_last_heartbeat_at: DateTime.utc_now(),
        health: :ok,
        last_heartbeat_at: DateTime.utc_now()
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp walk_to_swap_drain(loop, project, server) do
    Enum.reduce_while(1..8, nil, fn _, _ ->
      :ok = Loop.reevaluate_all(loop)
      att = open_attempt(project.id, server.id)

      if att && att.phase == :swap_drain do
        {:halt, att}
      else
        {:cont, att}
      end
    end) || flunk("swap never reached :swap_drain")
  end

  defp record_heartbeat(project, server, version, health, ts) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project.id,
        server_id: server.id,
        vm_name: "b104-vm",
        observed_version: version,
        observed_config_hash: "cfg-new",
        health: health,
        last_heartbeat_at: ts
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp open_attempt(project_id, server_id) do
    SwapAttempt
    |> Ash.Query.filter(project_id == ^project_id and server_id == ^server_id and is_nil(ended_at))
    |> Ash.read_one!(authorize?: false)
  end

  defp backdate_last_phase_at(attempt_id, seconds) do
    import Ecto.Query

    {1, _} =
      Repo.update_all(
        from(s in "swap_attempts", where: s.id == type(^attempt_id, Ecto.UUID)),
        set: [last_phase_at: DateTime.shift(DateTime.utc_now(), second: -seconds)]
      )

    :ok
  end

  # VM-strategy project with version drift (observed != desired, ready
  # artifact, healthy fresh heartbeat) → the Loop decides :swap_start_new.
  # B-731: land a NEW desired_version + its ready artifact, simulating a fresh
  # deploy arriving while a previous target is backing off.
  defp bump_desired_version!(project, hash) do
    server_names =
      ProjectIntent
      |> Ash.Query.filter(project_id == ^project.id)
      |> Ash.read_one!(authorize?: false)
      |> Map.get(:replica_servers)

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        artifact_hash: hash,
        status: :ready,
        present_on_servers: server_names
      },
      authorize?: false
    )
    |> Ash.create!()

    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{
        project_id: project.id,
        desired_version: hash,
        desired_config_hash: "cfg-new",
        replica_servers: server_names
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp swap_drift_scenario do
    project = Factory.create!(:project, %{slug: "b104-#{int()}"})
    server = Factory.create!(:server, %{name: "b104-srv-#{int()}"})

    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{
        project_id: project.id,
        desired_version: "art-new",
        desired_config_hash: "cfg-new",
        replica_servers: [server.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project.id,
        artifact_hash: "art-new",
        status: :ready,
        present_on_servers: [server.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project.id,
        server_id: server.id,
        vm_name: "b104-vm",
        observed_version: "art-old",
        observed_config_hash: "cfg-old",
        app_last_heartbeat_at: DateTime.utc_now(),
        health: :ok,
        last_heartbeat_at: DateTime.utc_now()
      },
      authorize?: false
    )
    |> Ash.create!()

    {project, server}
  end

  defp restore_env(key, nil), do: Application.delete_env(:ops_center, key)
  defp restore_env(key, value), do: Application.put_env(:ops_center, key, value)

  defp decision_count(project_id, server_id) do
    ReconcilerDecision
    |> Ash.read!(authorize?: false)
    |> Enum.count(fn d -> d.project_id == project_id and d.server_id == server_id end)
  end

  defp latest_decision_atom(project_id, server_id) do
    case ReconcilerDecision.latest_for(project_id, server_id, authorize?: false) do
      {:ok, %{decision: d}} -> d
      _ -> nil
    end
  end

  defp replica!(project_id, server_id) do
    ReplicaState
    |> Ash.Query.filter(project_id == ^project_id and server_id == ^server_id)
    |> Ash.read_one!(authorize?: false)
  end

  defp int, do: System.unique_integer([:positive])
end

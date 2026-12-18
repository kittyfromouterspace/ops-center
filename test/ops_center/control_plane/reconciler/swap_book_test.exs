defmodule OpsCenter.ControlPlane.Reconciler.SwapBookTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.Reconciler.SwapBook
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Factory

  require Ash.Query

  # B-109: production had 1931 abandoned@swap_drain rows in 30 days and
  # ZERO :converged rows ever — every successful swap was mislabeled
  # because the end-outcome was derived from the row's stale phase
  # (which never reaches :swap_reap_old; drain expiry decides the reap
  # directly). The outcome must come from the ACTION that completed.
  describe "B-109 terminal outcomes" do
    test "a successful :swap_reap_old dispatch ends the attempt :converged" do
      {ctx, _attempt} = ctx_with_open_attempt(phase: :swap_drain)

      assert :ok = SwapBook.record_outcome(:swap_reap_old, :ok, nil, ctx)

      attempt = reload_attempt(ctx)
      assert attempt.outcome == :converged
      assert attempt.ended_at
    end

    test "a successful :swap_rollback dispatch ends the attempt :rolled_back" do
      {ctx, _attempt} = ctx_with_open_attempt(phase: :swap_rollback)

      assert :ok = SwapBook.record_outcome(:swap_rollback, :ok, nil, ctx)

      attempt = reload_attempt(ctx)
      assert attempt.outcome == :rolled_back
      assert attempt.ended_at
    end

    test "ending with no open attempt is a no-op (pre-B-104 rows / already-abandoned swaps)" do
      project = Factory.create!(:project, %{slug: "sb-noop-#{int()}"})
      server = Factory.create!(:server, %{name: "sb-noop-srv-#{int()}"})

      ctx = %{
        project: project,
        server: server,
        intent: nil,
        replica: nil,
        artifact: nil,
        swap_attempt: nil,
        decision: %{desired_version: "art-new", swap_target_version: nil}
      }

      assert :ok = SwapBook.record_outcome(:swap_reap_old, :ok, nil, ctx)
    end

    test "a successful intermediate phase still advances, not ends" do
      {ctx, _attempt} = ctx_with_open_attempt(phase: :swap_health_check_new)

      assert :ok = SwapBook.record_outcome(:swap_health_check_new, :ok, nil, ctx)

      attempt = reload_attempt(ctx)
      assert is_nil(attempt.ended_at)
      assert attempt.phase == :swap_wait_haproxy
    end

    test "B-397: an http-less (:heartbeat) ctx.project skips the HAProxy gate — health_check_new → swap_drain" do
      # The fold regression: a co-located ingest/build/parse placement is
      # :heartbeat (no HAProxy backend). If it entered :swap_wait_haproxy it would
      # call haproxy_converge on a host with no edge and never converge (the
      # /etc/haproxy/services.d :eacces on server6). http_less?(ctx) must key on
      # the (placement-overlaid) project strategy the Loop threads in.
      {ctx, _attempt} =
        ctx_with_open_attempt(
          phase: :swap_health_check_new,
          project_attrs: %{health_check_strategy: :heartbeat}
        )

      assert :ok = SwapBook.record_outcome(:swap_health_check_new, :ok, nil, ctx)

      attempt = reload_attempt(ctx)
      assert is_nil(attempt.ended_at)
      assert attempt.phase == :swap_drain, "http-less placement must skip :swap_wait_haproxy"
    end
  end

  # B-111: the row must exist BEFORE the dispatch. A Fusebox start error
  # does not imply the VM didn't start — during the 2026-06-07 B-103
  # rollout a {:restart_failed, ...} dispatch left zero rows while the VM
  # came up, and the next tick converged past every gate.
  describe "B-111 ensure_attempt_open" do
    test "opens the attempt at :swap_start_new with target + previous snapshotted" do
      ctx = ctx_without_attempt()

      assert :ok = SwapBook.ensure_attempt_open(:swap_start_new, ctx)

      attempt = reload_attempt(ctx)
      assert attempt.phase == :swap_start_new
      assert attempt.target_version == "art-new"
      assert attempt.previous_version == "art-old"
      assert is_nil(attempt.ended_at)
    end

    test "no-ops when an attempt is already open (idempotent retry tick)" do
      ctx = ctx_without_attempt()

      assert :ok = SwapBook.ensure_attempt_open(:swap_start_new, ctx)
      first = reload_attempt(ctx)

      assert :ok = SwapBook.ensure_attempt_open(:swap_start_new, ctx)

      attempts =
        SwapAttempt
        |> Ash.Query.filter(project_id == ^ctx.project.id and server_id == ^ctx.server.id)
        |> Ash.read!(authorize?: false)

      assert [only] = attempts
      assert only.id == first.id
    end

    test "no-ops for non-swap_start_new actions" do
      ctx = ctx_without_attempt()

      for action <- [
            :apply_version,
            :apply_config,
            :swap_health_check_new,
            :swap_reap_old,
            :swap_rollback
          ] do
        assert :ok = SwapBook.ensure_attempt_open(action, ctx)
      end

      attempts =
        SwapAttempt
        |> Ash.Query.filter(project_id == ^ctx.project.id and server_id == ^ctx.server.id)
        |> Ash.read!(authorize?: false)

      assert attempts == []
    end

    test "a failed dispatch after ensure_attempt_open records the error on the open row" do
      ctx = ctx_without_attempt()

      assert :ok = SwapBook.ensure_attempt_open(:swap_start_new, ctx)

      assert :ok =
               SwapBook.record_outcome(
                 :swap_start_new,
                 :failed,
                 "{:restart_failed, \"beam.smp never appeared within 30s of daemon spawn\"}",
                 ctx
               )

      attempt = reload_attempt(ctx)
      assert is_nil(attempt.ended_at)
      assert attempt.phase == :swap_start_new
      assert attempt.error =~ "restart_failed"
    end
  end

  # B-337: :recreate_app_dead dispatches to the stop primitive (swap_reap) at the
  # dead VM's observed_version. Pure dispatch — no DB.
  defmodule RecordingActuator do
    @moduledoc false
    def swap_reap(_ctx, hash) do
      send(self(), {:swap_reap, hash})
      :ok
    end
  end

  describe "B-337 invoke_one(:recreate_app_dead)" do
    test "stops the dead VM at its observed (running) version" do
      ctx = %{decision: %{observed_version: "art-dead-hash"}}

      assert {:ok, nil} = SwapBook.invoke_one(RecordingActuator, :recreate_app_dead, ctx)
      assert_received {:swap_reap, "art-dead-hash"}
    end

    test "no-ops (does not stop anything) when observed_version is missing" do
      ctx = %{decision: %{observed_version: nil}}

      assert {:ok, nil} = SwapBook.invoke_one(RecordingActuator, :recreate_app_dead, ctx)
      refute_received {:swap_reap, _}
    end
  end

  # B-977: `swap_reap_old` is built to trust `swap_wait_haproxy`. So the gate's
  # load-bearing property is not "does it succeed" but "does a converge that did
  # not demonstrably land ever release the reaper". On 2026-08-07 it did: the
  # gate reported ok, the phase advanced to :swap_drain, and the drain timer
  # handed `swap_reap_old` the only live ops_center backend on server5.
  defmodule ConvergeActuator do
    @moduledoc false
    def swap_haproxy_converge(%{outcome: outcome}), do: outcome
  end

  describe "B-977 the HAProxy gate must not release the reaper on unverified work" do
    for {label, outcome} <- [
          {"an RPC error", {:error, :node_unreachable}},
          {"an unimplemented callee (B-050)", {:error, :haproxy_converge_not_implemented}},
          {"an RPC timeout", {:error, :timeout}},
          {"an unverified swing (B-977)", {:error, {:haproxy_not_serving_new_address, %{}}}},
          {"an unreadable HAProxy (B-977)", {:error, {:haproxy_unreadable, :socket_unavailable}}}
        ] do
      test "#{label} is a gate FAILURE, and the phase stays at :swap_wait_haproxy" do
        {ctx, _attempt} = ctx_with_open_attempt(phase: :swap_wait_haproxy)
        ctx = Map.put(ctx, :outcome, unquote(Macro.escape(outcome)))

        assert {:failed, msg} = SwapBook.invoke_one(ConvergeActuator, :swap_wait_haproxy, ctx)
        assert is_binary(msg)

        assert :ok = SwapBook.record_outcome(:swap_wait_haproxy, :failed, msg, ctx)

        attempt = reload_attempt(ctx)

        assert attempt.phase == :swap_wait_haproxy,
               "a failed HAProxy gate must not advance the swap — :swap_drain releases swap_reap_old"

        assert is_nil(attempt.ended_at)
        assert attempt.error
      end
    end

    test "anything that is not exactly :ok is a failure — no truthy return may pass" do
      # The actuator contract is `:ok | {:error, term}`. A callee that grew a
      # richer success shape (`{:ok, details}`, `true`, `:skipped`) must not be
      # read as convergence by accident.
      for outcome <- [{:ok, %{}}, true, :skipped, nil, {:badrpc, :nodedown}] do
        ctx = %{outcome: outcome}

        assert {:failed, _} = SwapBook.invoke_one(ConvergeActuator, :swap_wait_haproxy, ctx)
      end
    end

    test "a verified converge does advance to :swap_drain (the gate still passes real work)" do
      {ctx, _attempt} = ctx_with_open_attempt(phase: :swap_wait_haproxy)
      ctx = Map.put(ctx, :outcome, :ok)

      assert {:ok, nil} = SwapBook.invoke_one(ConvergeActuator, :swap_wait_haproxy, ctx)
      assert :ok = SwapBook.record_outcome(:swap_wait_haproxy, :ok, nil, ctx)

      assert reload_attempt(ctx).phase == :swap_drain
    end
  end

  defp ctx_without_attempt do
    project = Factory.create!(:project, %{slug: "sb-b111-#{int()}"})
    server = Factory.create!(:server, %{name: "sb-b111-srv-#{int()}"})

    %{
      project: project,
      server: server,
      intent: nil,
      replica: %{observed_version: "art-old"},
      artifact: nil,
      swap_attempt: nil,
      decision: %{desired_version: "art-new", swap_target_version: nil}
    }
  end

  defp ctx_with_open_attempt(opts) do
    project =
      Factory.create!(
        :project,
        Map.merge(%{slug: "sb-#{int()}"}, Keyword.get(opts, :project_attrs, %{}))
      )

    server = Factory.create!(:server, %{name: "sb-srv-#{int()}"})

    {:ok, attempt} =
      SwapAttempt
      |> Ash.Changeset.for_create(
        :start,
        %{
          project_id: project.id,
          server_id: server.id,
          target_version: "art-new",
          target_config_hash: nil,
          previous_version: "art-old"
        },
        authorize?: false
      )
      |> Ash.create(authorize?: false)

    attempt =
      case Keyword.get(opts, :phase, :swap_start_new) do
        :swap_start_new ->
          attempt

        phase ->
          attempt
          |> Ash.Changeset.for_update(:advance_phase, %{phase: phase}, authorize?: false)
          |> Ash.update!(authorize?: false)
      end

    ctx = %{
      project: project,
      server: server,
      intent: nil,
      replica: nil,
      artifact: nil,
      swap_attempt: attempt,
      decision: %{desired_version: "art-new", swap_target_version: "art-new"}
    }

    {ctx, attempt}
  end

  defp reload_attempt(ctx) do
    SwapAttempt
    |> Ash.Query.filter(project_id == ^ctx.project.id and server_id == ^ctx.server.id)
    |> Ash.read_one!(authorize?: false)
  end

  defp int, do: System.unique_integer([:positive])
end

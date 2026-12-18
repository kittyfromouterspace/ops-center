defmodule OpsCenter.ControlPlane.Reconciler.ActuatorTest do
  # async: false because we mutate process-global app config.
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.Reconciler.Actuator
  alias OpsCenter.ControlPlane.Reconciler.Loop
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory

  defmodule RecordingActuator do
    @moduledoc false
    @behaviour Actuator

    def child_spec(_), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}
    def start_link, do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def calls, do: Agent.get(__MODULE__, & &1)

    def set_outcome(outcome), do: Agent.update(__MODULE__, &[{:outcome, outcome} | &1])

    @impl true
    def apply_version(ctx) do
      Agent.update(__MODULE__, &[{:apply_version, key(ctx)} | &1])
      pop_outcome()
    end

    @impl true
    def apply_config(ctx) do
      Agent.update(__MODULE__, &[{:apply_config, key(ctx)} | &1])
      pop_outcome()
    end

    @impl true
    def swap_start_new(ctx) do
      Agent.update(__MODULE__, &[{:swap_start_new, key(ctx)} | &1])
      pop_outcome()
    end

    @impl true
    def swap_health_check_new(ctx) do
      Agent.update(__MODULE__, &[{:swap_health_check_new, key(ctx)} | &1])
      pop_outcome()
    end

    @impl true
    def swap_reap(ctx, target) do
      Agent.update(__MODULE__, &[{:swap_reap, {key(ctx), target}} | &1])
      pop_outcome()
    end

    defp key(%{project: %{slug: slug}, server: %{name: name}}), do: {slug, name}

    defp pop_outcome do
      Agent.get_and_update(__MODULE__, fn list ->
        case Enum.split_with(list, fn {tag, _} -> tag == :outcome end) do
          {[{:outcome, o} | rest_outcomes], rest} ->
            {o, rest_outcomes ++ rest}

          {[], _} ->
            {:ok, list}
        end
      end)
    end
  end

  # Both processes go under the test supervisor, which stops them before any
  # on_exit runs. Started with start_link and stopped from on_exit, they were
  # linked to the test process and already dying when on_exit checked
  # `whereis`/`alive?`, so the stop could exit with :noproc (flaky teardown).
  setup do
    start_supervised!(RecordingActuator)

    prev_mode = Application.get_env(:ops_center, :reconciler_mode)
    prev_actuator = Application.get_env(:ops_center, :reconciler_actuator)

    on_exit(fn ->
      restore(:reconciler_mode, prev_mode)
      restore(:reconciler_actuator, prev_actuator)
    end)

    pid = start_supervised!({Loop, name: nil, subscribe?: false, seed?: false})

    %{loop: pid}
  end

  describe "shadow mode (default)" do
    test "persists shadow:true and does not call the actuator", %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_mode, :shadow)
      Application.put_env(:ops_center, :reconciler_actuator, RecordingActuator)

      project = Factory.create!(:project, %{slug: "shadow-#{int()}"})
      server = Factory.create!(:server, %{name: "shadow-srv-#{int()}"})

      seed_pair(project, server, intent_version: "art-x", artifact_status: :ready)

      heartbeat(project, server, observed_version: "art-OLD", health: :ok)

      :ok = Loop.reevaluate_all(loop)

      {:ok, decision} = ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)
      # VM-strategy default → version drift now produces :swap_start_new (manifest §3.4.1)
      assert decision.decision == :swap_start_new
      assert decision.shadow == true
      assert decision.actuator_outcome == :not_attempted
      assert RecordingActuator.calls() == []
    end
  end

  describe "authoritative mode" do
    test "calls actuator on :swap_start_new, persists shadow:false + outcome :ok", %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.put_env(:ops_center, :reconciler_actuator, RecordingActuator)

      project = Factory.create!(:project, %{slug: "auth-#{int()}"})
      server = Factory.create!(:server, %{name: "auth-srv-#{int()}"})

      seed_pair(project, server, intent_version: "art-y", artifact_status: :ready)
      heartbeat(project, server, observed_version: "art-OLD", health: :ok)

      :ok = Loop.reevaluate_all(loop)

      {:ok, decision} = ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)
      assert decision.decision == :swap_start_new
      assert decision.shadow == false
      assert decision.actuator_outcome == :ok

      calls = RecordingActuator.calls()
      assert Enum.any?(calls, fn c -> match?({:swap_start_new, {_, _}}, c) end)
    end

    test "actuator failure is recorded as :failed with the error term", %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.put_env(:ops_center, :reconciler_actuator, RecordingActuator)

      project = Factory.create!(:project, %{slug: "fail-#{int()}"})
      server = Factory.create!(:server, %{name: "fail-srv-#{int()}"})

      seed_pair(project, server, intent_version: "art-z", artifact_status: :ready)
      heartbeat(project, server, observed_version: "art-OLD", health: :ok)

      RecordingActuator.set_outcome({:error, :busted})

      :ok = Loop.reevaluate_all(loop)

      {:ok, decision} = ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)
      assert decision.decision == :swap_start_new
      assert decision.shadow == false
      assert decision.actuator_outcome == :failed
      assert decision.actuator_error =~ "busted"
    end

    test "non-action decisions (:converged, :await_*) do not call actuator", %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.put_env(:ops_center, :reconciler_actuator, RecordingActuator)

      project = Factory.create!(:project, %{slug: "conv-#{int()}"})
      server = Factory.create!(:server, %{name: "conv-srv-#{int()}"})

      seed_pair(project, server, intent_version: "art-c", artifact_status: :ready)
      # Heartbeat reports the same version → :converged
      heartbeat(project, server, observed_version: "art-c", health: :ok)

      :ok = Loop.reevaluate_all(loop)

      {:ok, decision} = ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)
      assert decision.decision == :converged
      assert decision.actuator_outcome == :not_attempted
      assert RecordingActuator.calls() == []
    end
  end

  # B-3256: one evaluator. On 2026-11-29 both ops_center nodes dispatched the same
  # swap decisions for example_app; the per-placement advisory lock serialised them
  # but could not stop the second (stale) one.
  describe "leader-only evaluation (B-3256)" do
    setup do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)
      Application.put_env(:ops_center, :reconciler_actuator, RecordingActuator)
      on_exit(fn -> Application.delete_env(:ops_center, :reconciler_leader_check) end)
      :ok
    end

    test "a follower neither evaluates nor actuates", %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_leader_check, fn -> false end)

      project = Factory.create!(:project, %{slug: "follower-#{int()}"})
      server = Factory.create!(:server, %{name: "follower-srv-#{int()}"})
      seed_pair(project, server, intent_version: "art-f", artifact_status: :ready)
      heartbeat(project, server, observed_version: "art-OLD", health: :ok)

      :ok = Loop.reevaluate_all(loop)

      assert RecordingActuator.calls() == []
      # No decision row either: a follower writing its own rows is how every
      # decision was persisted twice.
      refute match?(
               {:ok, %ReconcilerDecision{}},
               ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)
             )
    end

    test "the leader evaluates and actuates", %{loop: loop} do
      Application.put_env(:ops_center, :reconciler_leader_check, fn -> true end)

      project = Factory.create!(:project, %{slug: "leader-#{int()}"})
      server = Factory.create!(:server, %{name: "leader-srv-#{int()}"})
      seed_pair(project, server, intent_version: "art-l", artifact_status: :ready)
      heartbeat(project, server, observed_version: "art-OLD", health: :ok)

      :ok = Loop.reevaluate_all(loop)

      assert {:swap_start_new, {project.slug, server.name}} in RecordingActuator.calls()
    end

    test "leadership fails closed and the flag restores every-node evaluation" do
      Application.delete_env(:ops_center, :reconciler_leader_check)
      prev = Application.get_env(:ops_center, :reconciler_leader_only)
      on_exit(fn -> restore(:reconciler_leader_only, prev) end)

      # Tests run no Oban peer, so leader?/0 fails closed: leader-only means no.
      Application.put_env(:ops_center, :reconciler_leader_only, true)
      refute Loop.actuating_node?()

      Application.put_env(:ops_center, :reconciler_leader_only, false)
      assert Loop.actuating_node?()
    end
  end

  defp seed_pair(project, server, opts) do
    intent_version = Keyword.fetch!(opts, :intent_version)
    artifact_status = Keyword.fetch!(opts, :artifact_status)

    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{
        project_id: project.id,
        desired_version: intent_version,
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
        artifact_hash: intent_version,
        status: artifact_status,
        present_on_servers: [server.name]
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp heartbeat(project, server, opts) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project.id,
        server_id: server.id,
        vm_name: "vm-#{int()}",
        observed_version: opts[:observed_version],
        health: opts[:health] || :ok,
        last_heartbeat_at: DateTime.utc_now(),
        # a converged HTTP app posts an in-VM heartbeat; nil for a :down replica
        app_last_heartbeat_at: if((opts[:health] || :ok) == :ok, do: DateTime.utc_now())
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp restore(key, nil), do: Application.delete_env(:ops_center, key)
  defp restore(key, prev), do: Application.put_env(:ops_center, key, prev)

  defp int, do: System.unique_integer([:positive])
end

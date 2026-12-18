defmodule OpsCenter.Jobs.ReconcilerShadowRunTest do
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.ReconcilerShadowRun

  require Ash.Query

  describe "perform/1" do
    test "no-op when there are no intents" do
      assert :ok = ReconcilerShadowRun.perform(%Oban.Job{})
    end

    test "records :await_artifact when intent has desired_version but no artifact row" do
      project = Factory.create!(:project, %{slug: "shadow-#{int()}"})
      server = Factory.create!(:server, %{name: "shadow-srv-#{int()}"})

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

      assert :ok = ReconcilerShadowRun.perform(%Oban.Job{})

      {:ok, decision} =
        ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)

      assert decision.decision == :await_artifact
      assert decision.shadow == true
      assert decision.desired_version == "art-x"
    end

    # B-172: a missing replica on a server the intent names is a cold-start
    # placement, not an await — pre-B-172 this recorded :await_heartbeat
    # forever (chicken-and-egg: the ReplicaState row only comes from a
    # heartbeat, which needs the VM this decision should place).
    test "records :swap_start_new (cold start) when no replica row exists" do
      project = Factory.create!(:project, %{slug: "shadow-hb-#{int()}"})
      server = Factory.create!(:server, %{name: "shadow-hb-srv-#{int()}"})

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_version: "art-y",
          desired_config_hash: "cfg-y",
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
          artifact_hash: "art-y",
          status: :ready,
          present_on_servers: [server.name]
        },
        authorize?: false
      )
      |> Ash.create!()

      assert :ok = ReconcilerShadowRun.perform(%Oban.Job{})

      {:ok, decision} =
        ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)

      assert decision.decision == :swap_start_new
    end

    test "records :converged when version + config + health all match" do
      project = Factory.create!(:project, %{slug: "shadow-conv-#{int()}"})
      server = Factory.create!(:server, %{name: "shadow-conv-srv-#{int()}"})

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_version: "art-z",
          desired_config_hash: "cfg-z",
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
          artifact_hash: "art-z",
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
          vm_name: "conv-vm",
          observed_version: "art-z",
          observed_config_hash: "cfg-z",
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()

      assert :ok = ReconcilerShadowRun.perform(%Oban.Job{})

      {:ok, decision} =
        ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)

      assert decision.decision == :converged
    end

    test "records :paused when intent.paused == true" do
      project = Factory.create!(:project, %{slug: "shadow-pause-#{int()}"})
      server = Factory.create!(:server, %{name: "shadow-pause-srv-#{int()}"})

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

      assert :ok = ReconcilerShadowRun.perform(%Oban.Job{})

      {:ok, decision} =
        ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)

      assert decision.decision == :paused
    end

    test "skips replica_servers with no matching Server row, no crash" do
      project = Factory.create!(:project, %{slug: "shadow-orphan-#{int()}"})

      ProjectIntent
      |> Ash.Changeset.for_create(
        :upsert_for_project,
        %{
          project_id: project.id,
          desired_version: "art-q",
          replica_servers: ["nonexistent-server"]
        },
        authorize?: false
      )
      |> Ash.create!()

      assert :ok = ReconcilerShadowRun.perform(%Oban.Job{})
    end
  end

  describe "B-014 full authoritative dispatch" do
    setup do
      prev = Application.get_env(:ops_center, :reconciler_mode)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:ops_center, :reconciler_mode),
          else: Application.put_env(:ops_center, :reconciler_mode, prev)
      end)

      :ok
    end

    # In test environment the Reconciler.Loop is not started (no Application),
    # so loop_dead?() always returns true. Shadow mode is the gate: in :shadow,
    # dispatch never fires. In :authoritative with Loop dead, it fires after thresholds.

    test "shadow mode: does not dispatch even when Loop is dead and swap is stale" do
      Application.put_env(:ops_center, :reconciler_mode, :shadow)

      {project, server, _intent, _artifact, _replica} = setup_apply_version_scenario()

      {:ok, _} =
        SwapAttempt
        |> Ash.Changeset.for_create(
          :start,
          %{
            project_id: project.id,
            server_id: server.id,
            target_version: "art-dispatch",
            target_config_hash: nil,
            previous_version: nil
          },
          authorize?: false
        )
        |> Ash.create(authorize?: false)

      # Stamp a stale last_phase_at manually
      {:ok, attempt} =
        SwapAttempt
        |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id and is_nil(ended_at))
        |> Ash.read_one(authorize?: false)

      {:ok, _} =
        attempt
        |> Ash.Changeset.for_update(:advance_phase, %{phase: :swap_start_new}, authorize?: false)
        |> Ash.update(authorize?: false)

      # No dispatch — shadow mode blocks it
      log = capture_log(fn -> assert :ok = ReconcilerShadowRun.perform(%Oban.Job{}) end)
      refute log =~ "stale-swap rescue"
    end

    test "authoritative + Loop dead + stale swap → dispatches rescue" do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)

      {project, server, _intent, _artifact, _replica} = setup_apply_version_scenario()

      {:ok, _} =
        SwapAttempt
        |> Ash.Changeset.for_create(
          :start,
          %{
            project_id: project.id,
            server_id: server.id,
            target_version: "art-dispatch",
            target_config_hash: nil,
            previous_version: nil
          },
          authorize?: false
        )
        |> Ash.create(authorize?: false)

      # Advance phase to make it look started
      {:ok, attempt} =
        SwapAttempt
        |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id and is_nil(ended_at))
        |> Ash.read_one(authorize?: false)

      {:ok, attempt} =
        attempt
        |> Ash.Changeset.for_update(:advance_phase, %{phase: :swap_start_new}, authorize?: false)
        |> Ash.update(authorize?: false)

      # Force-stamp last_phase_at to > @loop_dead_stale_threshold_ms ago
      # by directly updating (test-only manipulation via raw Ecto)
      stale_at = DateTime.shift(DateTime.utc_now(), second: -200)
      {:ok, bin_id} = Ecto.UUID.dump(attempt.id)

      OpsCenter.Repo.query!(
        "UPDATE swap_attempts SET last_phase_at = $1 WHERE id = $2",
        [stale_at, bin_id]
      )

      # Loop is not started in test env → loop_dead? == true
      # Threshold is @loop_dead_stale_threshold_ms = 90s; our stale_at is 200s ago
      log = capture_log(fn -> assert :ok = ReconcilerShadowRun.perform(%Oban.Job{}) end)
      assert log =~ "stale-swap rescue"

      # B-104: the rescue dispatch must drive the SwapAttempt state
      # machine, not just fire the primitive. A successful
      # :swap_start_new advances the open attempt to the health check.
      {:ok, rescued} =
        SwapAttempt
        |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id and is_nil(ended_at))
        |> Ash.read_one(authorize?: false)

      assert rescued.phase == :swap_health_check_new
    end

    test "B-104: loop-dead initiate of a swap creates the SwapAttempt row" do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)

      # VM-strategy project with version drift → :swap_start_new decision.
      # Before B-104 the dispatch invoked start_vm_for_version but wrote
      # no SwapAttempt row — the swap ran with no health gate, no haproxy
      # gate, no drain, no audit trail (the 2026-06-07 example_app deploy).
      {project, server, _intent, _artifact, _replica} = setup_apply_version_scenario()

      log = capture_log(fn -> assert :ok = ReconcilerShadowRun.perform(%Oban.Job{}) end)
      assert log =~ "loop-dead initiate"

      {:ok, attempt} =
        SwapAttempt
        |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id and is_nil(ended_at))
        |> Ash.read_one(authorize?: false)

      assert attempt, "B-104: ShadowRun dispatch must leave a SwapAttempt audit trail"
      assert attempt.target_version == "art-dispatch"
      assert attempt.previous_version == "old-version"
      # The successful :swap_start_new dispatch advances bookkeeping to
      # the next phase, same as the Loop's path.
      assert attempt.phase == :swap_health_check_new
    end

    test "B-104: bare-metal project evaluates as :apply_version, not :swap_start_new" do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)

      # ShadowRun used to omit `project` from the evaluate ctx, so
      # vm_strategy?/1 defaulted to VM-strategy for every project and a
      # loop-dead rescue would dispatch VM-swap primitives at a
      # bare-metal target (fusebox).
      {project, server, _intent, _artifact, _replica} =
        setup_apply_version_scenario(deploy_strategy: :bare_metal)

      capture_log(fn -> assert :ok = ReconcilerShadowRun.perform(%Oban.Job{}) end)

      {:ok, decision} =
        ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)

      assert decision.decision == :apply_version

      # And no SwapAttempt row: bare-metal stays on the single-shot path.
      {:ok, attempt} =
        SwapAttempt
        |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id and is_nil(ended_at))
        |> Ash.read_one(authorize?: false)

      assert is_nil(attempt)
    end

    test "authoritative + Loop dead + no swap → dispatches initiate (VM project, nil last_apply_attempted_at)" do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)

      # VM projects never stamp last_apply_attempted_at (only bare-metal :apply_version does).
      # nil → intent_waited_long_enough? returns true → initiate immediately.
      {_project, _server, _intent, _artifact, _replica} = setup_apply_version_scenario()

      log = capture_log(fn -> assert :ok = ReconcilerShadowRun.perform(%Oban.Job{}) end)
      assert log =~ "loop-dead initiate"
    end

    test "authoritative + Loop dead + no swap + recent bare-metal apply → does not dispatch" do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)

      # Simulate a bare-metal project that was applied 10s ago.
      # Replica has last_apply_attempted_at 10s ago (< 90s threshold).
      recent_attempt_at = DateTime.shift(DateTime.utc_now(), second: -10)

      {_project, _server, _intent, _artifact, _replica} =
        setup_apply_version_scenario(last_apply_attempted_at: recent_attempt_at)

      log = capture_log(fn -> assert :ok = ReconcilerShadowRun.perform(%Oban.Job{}) end)
      refute log =~ "loop-dead initiate"
    end
  end

  describe "B-1462 step 3: fallback refuses unsupported placement shapes" do
    setup do
      prev = Application.get_env(:ops_center, :reconciler_mode)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:ops_center, :reconciler_mode),
          else: Application.put_env(:ops_center, :reconciler_mode, prev)
      end)

      :ok
    end

    defp create_placement!(project, server, name) do
      Placement
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: project.id, server_name: server.name, name: name},
        authorize?: false
      )
      |> Ash.create!()
    end

    test "predicate: none and single-default are supported; co-located and non-default are not" do
      project = Factory.create!(:project, %{slug: "b1462-pred-#{int()}"})
      server = Factory.create!(:server, %{name: "b1462-pred-srv-#{int()}"})

      assert ReconcilerShadowRun.fallback_shape_supported?([])

      assert ReconcilerShadowRun.fallback_shape_supported?([
               create_placement!(project, server, "default")
             ])

      refute ReconcilerShadowRun.fallback_shape_supported?([
               create_placement!(project, server, "ingest"),
               create_placement!(project, server, "build")
             ])

      refute ReconcilerShadowRun.fallback_shape_supported?([
               create_placement!(project, server, "web")
             ])
    end

    test "two co-located placements on one host → REFUSED: no decision, no SwapAttempt, loud log" do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)

      {project, server, _intent, _artifact, _replica} = setup_apply_version_scenario()

      create_placement!(project, server, "default")
      create_placement!(project, server, "ingest")

      log = capture_log(fn -> assert :ok = ReconcilerShadowRun.perform(%Oban.Job{}) end)
      assert log =~ "REFUSED authoritative fallback"
      assert log =~ "unsupported_placement_shape"

      # The pair is skipped entirely: no default-placement decision is
      # invented, and the loop-dead initiate must not dispatch into an
      # arbitrary non-default replica's actuation context.
      refute match?(
               {:ok, %ReconcilerDecision{}},
               ReconcilerDecision.latest_for(project.id, server.id, authorize?: false)
             )

      {:ok, attempt} =
        SwapAttempt
        |> Ash.Query.filter(project_id == ^project.id and server_id == ^server.id and is_nil(ended_at))
        |> Ash.read_one(authorize?: false)

      assert is_nil(attempt)
    end

    test "a single non-default placement on the host is refused too" do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)

      {project, server, _intent, _artifact, _replica} = setup_apply_version_scenario()
      create_placement!(project, server, "web")

      log = capture_log(fn -> assert :ok = ReconcilerShadowRun.perform(%Oban.Job{}) end)
      assert log =~ "unsupported_placement_shape"
    end

    test "a single default placement keeps full fallback coverage" do
      Application.put_env(:ops_center, :reconciler_mode, :authoritative)

      {project, server, _intent, _artifact, _replica} = setup_apply_version_scenario()
      create_placement!(project, server, "default")

      log = capture_log(fn -> assert :ok = ReconcilerShadowRun.perform(%Oban.Job{}) end)
      assert log =~ "loop-dead initiate"
      refute log =~ "unsupported_placement_shape"
    end
  end

  # Sets up a scenario where the reconciler would decide :apply_version:
  # intent with desired_version, ready artifact on server, replica with
  # non-matching observed_version so :apply_version is the decision.
  defp setup_apply_version_scenario(opts \\ []) do
    project =
      Factory.create!(:project, %{
        slug: "b014-#{int()}",
        deploy_strategy: Keyword.get(opts, :deploy_strategy, :self_deploy)
      })

    server = Factory.create!(:server, %{name: "b014-srv-#{int()}"})
    version = "art-dispatch"

    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{
        project_id: project.id,
        desired_version: version,
        desired_config_hash: "cfg-dispatch",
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
        artifact_hash: version,
        status: :ready,
        present_on_servers: [server.name]
      },
      authorize?: false
    )
    |> Ash.create!()

    {:ok, [intent]} =
      ProjectIntent
      |> Ash.Query.filter(project_id == ^project.id)
      |> Ash.read(authorize?: false)

    # Replica has a different observed_version → :apply_version decision
    replica =
      ReplicaState
      |> Ash.Changeset.for_create(
        :record_heartbeat,
        %{
          project_id: project.id,
          server_id: server.id,
          vm_name: "b014-vm",
          observed_version: "old-version",
          observed_config_hash: "old-cfg",
          app_last_heartbeat_at: DateTime.utc_now(),
          health: :ok,
          last_heartbeat_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!()

    # Stamp last_apply_attempted_at via raw SQL (record_heartbeat doesn't accept it)
    case Keyword.get(opts, :last_apply_attempted_at) do
      nil ->
        :ok

      at ->
        {:ok, bin_id} = Ecto.UUID.dump(replica.id)

        OpsCenter.Repo.query!(
          "UPDATE replica_states SET last_apply_attempted_at = $1 WHERE id = $2",
          [at, bin_id]
        )
    end

    {:ok, [artifact]} =
      BuildArtifact
      |> Ash.Query.filter(project_id == ^project.id and artifact_hash == ^version)
      |> Ash.read(authorize?: false)

    {project, server, intent, artifact, replica}
  end

  defp int, do: System.unique_integer([:positive])
end

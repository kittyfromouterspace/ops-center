defmodule OpsCenter.Jobs.ReconcilerShadowRun do
  @moduledoc """
  Shadow-mode reconciler runner.

  Every minute, for every `(project, server)` pair declared in some
  `ProjectIntent.replica_servers`, evaluate `Reconciler.evaluate/1`
  and persist the result as a `ReconcilerDecision` row with
  `shadow: true`. **Does not act on the decision.**

  Operators read the resulting decisions from the `/drift` page and
  from `mix ecto.psql` queries. Any decision other than `:converged`
  in steady state is a signal to investigate the system *or the
  reconciler logic* — both are valid outcomes from shadow mode.

  See `docs/future-architecture.md`.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Placements
  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.ControlPlane.Reconciler.Actuator
  alias OpsCenter.ControlPlane.Reconciler.Decision
  alias OpsCenter.ControlPlane.Reconciler.Dispatch
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt

  require Ash.Query
  require Logger

  @impl Oban.Worker
  def perform(_job) do
    case SafeRead.read(ProjectIntent, authorize?: false) do
      {:ok, []} ->
        Logger.debug("ReconcilerShadowRun: no intents")
        :ok

      {:ok, intents} ->
        do_run(intents)

      {:error, reason} ->
        Logger.warning("ReconcilerShadowRun: intent read failed (degraded): #{inspect(reason)}")
        :ok
    end
  end

  # B-014: adaptive stale thresholds.
  # When the Loop is alive, give it 5 min to advance a stale swap before
  # the Oban tick intervenes — the Loop may be legitimately slow (large DB
  # query, Fusebox RPC backoff). When the Loop is dead, shorten to 90s
  # (~1.5× the 60s Oban tick cadence) so the tick becomes the primary actor
  # on the next 1-2 fires.
  @stale_phase_threshold_ms 300_000
  @loop_dead_stale_threshold_ms 90_000
  # How long we wait after an intent becomes actionable before the Oban tick
  # initiates a NEW swap or apply (when Loop is dead and no attempt exists).
  # 90s = 1.5 × the Oban interval, giving the just-restarted Loop one clear
  # chance to act before the tick takes over.
  @loop_dead_initiate_threshold_ms 90_000

  @command_decisions [
    :apply_version,
    :apply_config,
    :swap_start_new,
    :swap_health_check_new,
    :swap_wait_haproxy,
    :swap_reap_old,
    :swap_rollback
  ]

  # Actions that initiate NEW work rather than advance in-flight work.
  # When Loop is dead and no SwapAttempt exists, the Oban tick can initiate
  # these after @loop_dead_initiate_threshold_ms.
  #
  # :swap_start_new is included: VM-strategy projects start a phased swap with
  # this action. bare-metal uses :apply_version. Both should be rescued when
  # the Loop is dead and no attempt is in flight.
  @initiate_actions [:apply_version, :apply_config, :swap_start_new]

  defp do_run(intents) do
    replicas = safe_read(ReplicaState)
    artifacts = safe_read(BuildArtifact)
    servers = safe_read(Server)
    projects = safe_read(Project)
    # B-012: include the open SwapAttempt rows so the shadow decision
    # matches what the Loop sees. Otherwise shadow + reactive
    # decisions could disagree when a swap is in flight.
    open_attempts = safe_read(Ash.Query.filter(SwapAttempt, is_nil(ended_at)))

    server_by_name = Map.new(servers, &{&1.name, &1})
    project_by_id = Map.new(projects, &{&1.id, &1})
    replica_by_key = Map.new(replicas, &{{&1.project_id, &1.server_id}, &1})
    attempt_by_key = Map.new(open_attempts, &{{&1.project_id, &1.server_id}, &1})

    artifact_by_key =
      artifacts
      |> Enum.group_by(&{&1.project_id, &1.artifact_hash})
      |> Map.new(fn {k, [a | _]} -> {k, a} end)

    decisions =
      Enum.flat_map(intents, fn intent ->
        Enum.flat_map(intent.replica_servers || [], fn server_name ->
          case evaluate_and_record(
                 intent,
                 server_name,
                 server_by_name,
                 replica_by_key,
                 attempt_by_key,
                 artifact_by_key,
                 project_by_id
               ) do
            :refused -> []
            decision -> [decision]
          end
        end)
      end)

    log_summary(decisions)
    :ok
  end

  defp evaluate_and_record(
         raw_intent,
         server_name,
         server_by_name,
         replica_by_key,
         attempt_by_key,
         artifact_by_key,
         project_by_id
       ) do
    server = Map.get(server_by_name, server_name)
    project = Map.get(project_by_id, raw_intent.project_id)

    # B-1462 step 3 (CP-02/CP-03, interim until the Reconciler.Dispatch
    # extraction): this fallback keys its replica/attempt maps on
    # (project, server) and hardcodes placement "default" — a shape that
    # cannot represent co-located placements (example_app holds two placements
    # each on a compute host and a build host). For such pairs an arbitrary non-default
    # replica/attempt would be paired with default-placement intent and
    # dispatch ctx, with no advisory lock. Refusing is strictly safer than
    # guessing: the pair is skipped loudly and remains covered by the
    # reactive Loop, which is placement-aware.
    placements =
      if is_nil(project) or is_nil(server),
        do: [],
        else: placements_on_server(project, server_name)

    if not is_nil(project) and not is_nil(server) and
         not fallback_shape_supported?(placements) do
      Logger.warning(
        "ReconcilerShadowRun: REFUSED authoritative fallback project=#{project.slug} " <>
          "server=#{server_name} reason=unsupported_placement_shape " <>
          "placements=#{Enum.map_join(placements, ",", & &1.name)}"
      )

      :refused
    else
      evaluate_supported(
        raw_intent,
        server_name,
        server,
        project,
        project_by_id,
        replica_by_key,
        attempt_by_key,
        artifact_by_key
      )
    end
  end

  @doc """
  B-1462 step 3: is the (project, server) shape one this fallback can
  represent? Supported: no placements (project-level fallback is correct) or
  exactly one placement named "default" (what the hardcoded placement_name
  means). Anything else — co-located placements, or a single non-default
  placement — would be silently re-keyed onto "default" and must be refused.
  """
  def fallback_shape_supported?([%Placement{name: "default"}]), do: true
  def fallback_shape_supported?([]), do: true
  def fallback_shape_supported?(_unsupported), do: false

  defp placements_on_server(project, server_name) do
    project.id
    |> Placement.for_project!(authorize?: false)
    |> Enum.filter(&(&1.server_name == server_name))
  rescue
    # A transient lookup failure must not strip fallback coverage from the
    # whole fleet — proceed with the pre-B-397 project-level behavior.
    _ -> []
  end

  defp evaluate_supported(
         raw_intent,
         server_name,
         server,
         project,
         project_by_id,
         replica_by_key,
         attempt_by_key,
         artifact_by_key
       ) do
    # B-396/B-410: per-placement pin — overlay this replica's Placement
    # desired_version/version_pinned so the shadow decision matches what the
    # Loop now decides (ingest/build hold their pin while web rolls).
    # Byte-identical to `raw_intent` when no placement exists or it mirrors the
    # intent. Threaded as `intent` from here down (artifact lookup, evaluate,
    # loop-dead dispatch) so shadow + reactive paths agree. NB: this shadow path
    # still enumerates per `intent.replica_servers` → the rolling "default"
    # placement; full per-placement (composition) enumeration to match the Loop
    # for co-located projects rides the B-397 cutover.
    intent = Placements.effective_intent(project, server_name, "default", raw_intent)

    replica =
      server && Map.get(replica_by_key, {intent.project_id, server.id})

    swap_attempt =
      server && Map.get(attempt_by_key, {intent.project_id, server.id})

    artifact =
      intent.desired_version &&
        Map.get(artifact_by_key, {intent.project_id, intent.desired_version})

    # B-104: pass `project` so deploy-strategy branching matches the Loop.
    # Without it, `vm_strategy?/1` defaulted to VM-strategy for EVERY
    # project — the shadow decision for a bare-metal project (fusebox)
    # was :swap_start_new where the Loop decides :apply_version /
    # :bare_metal_in_flight, and a loop-dead rescue would have dispatched
    # VM-swap primitives at a bare-metal target.
    decision =
      Reconciler.evaluate(%{
        intent: intent,
        replica: replica,
        swap_attempt: swap_attempt,
        artifact: artifact,
        server_name: server_name,
        project: project
      })

    persist(intent, server, decision)

    # B-014: full authoritative dispatch — rescue stale in-flight swaps
    # and initiate new work when the Loop is dead.
    maybe_dispatch(decision, swap_attempt, intent, server, replica, artifact, project_by_id)

    decision
  end

  defp persist(_intent, nil, _decision) do
    # Server name from intent.replica_servers does not match any Server
    # row. Log it; we can't write a decision without a server FK.
    :ok
  end

  defp persist(intent, server, %Decision{} = decision) do
    attrs = %{
      project_id: intent.project_id,
      server_id: server.id,
      decision: decision.decision,
      reason: decision.reason,
      desired_version: decision.desired_version,
      observed_version: decision.observed_version,
      desired_config_hash: decision.desired_config_hash,
      observed_config_hash: decision.observed_config_hash,
      health: decision.health,
      shadow: true,
      metadata: decision.metadata
    }

    # B-472: recording the decision is pure observability and MUST NOT gate the
    # actuation that follows (`maybe_dispatch/*` in the Loop-dead rescue path).
    # Persist fail-soft — a validation error (e.g. a future decision atom not yet
    # in the `one_of`), a DB error, or any unexpected raise/exit degrades to a
    # logged warning; the telemetry heartbeat below still fires and the caller
    # keeps converging. The decision table is a liveness series, not a lock.
    try do
      case ReconcilerDecision
           |> Ash.Changeset.for_create(:record, attrs, authorize?: false)
           |> Ash.create() do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "ReconcilerShadowRun: failed to record decision project=#{intent.project_id} server=#{server.name} decision=#{inspect(decision.decision)} reason=#{inspect(reason)}"
          )
      end
    rescue
      e ->
        Logger.warning(
          "ReconcilerShadowRun: decision persist crashed (swallowed) project=#{intent.project_id} server=#{server.name} decision=#{inspect(decision.decision)} error=#{Exception.message(e)}"
        )
    catch
      kind, reason ->
        Logger.warning(
          "ReconcilerShadowRun: decision persist threw #{kind} (swallowed) project=#{intent.project_id} server=#{server.name} decision=#{inspect(decision.decision)} reason=#{inspect(reason)}"
        )
    end

    # Tier 1 monitoring foundation (proposal §5.1) — emits even on DB
    # write failure (the rule manager wants the decision shape, not the
    # row). This is the heartbeat that powers Alert 3 (reconciler silent):
    # if no `[:ops_center, :reconciler, :decided]` event has fired in
    # 3+ minutes, the reconciler itself is dead.
    :telemetry.execute(
      [:ops_center, :reconciler, :decided],
      %{},
      %{
        source: :shadow_run,
        project_id: intent.project_id,
        server_id: server.id,
        decision: decision.decision,
        swap_phase: decision.swap_phase
      }
    )
  end

  # B-014 full authoritative dispatch.
  #
  # Two sub-cases handled:
  #
  # (A) In-flight swap is stale — the Loop hasn't advanced it within the
  #     threshold. Threshold is adaptive: shorter when the Loop is dead
  #     so the Oban tick becomes the primary actor quickly.
  #
  # (B) No swap in flight + Loop is dead + intent has been actionable long
  #     enough — the Loop never initiated; the Oban tick takes over.
  #
  # Both cases respect Actuator.mode(): we only dispatch in authoritative
  # mode. Shadow mode is read-only (decisions are logged, not executed).

  defp maybe_dispatch(
         %Decision{decision: action} = decision,
         swap_attempt,
         intent,
         server,
         replica,
         artifact,
         project_by_id
       )
       when action in @command_decisions do
    mode = Actuator.mode()

    if mode == :authoritative do
      dead? = loop_dead?()

      cond do
        # Case A: stale in-flight swap
        not is_nil(swap_attempt) ->
          threshold =
            if dead?, do: @loop_dead_stale_threshold_ms, else: @stale_phase_threshold_ms

          now = DateTime.utc_now()
          last_phase_at = swap_attempt.last_phase_at

          stale? =
            last_phase_at &&
              DateTime.diff(now, last_phase_at, :millisecond) > threshold

          if stale? do
            dispatch_actuator(
              action,
              decision,
              swap_attempt,
              intent,
              server,
              replica,
              artifact,
              project_by_id,
              tag: "stale-swap rescue"
            )
          end

        # Case B: no swap yet, Loop is dead, intent has waited long enough
        is_nil(swap_attempt) and dead? and action in @initiate_actions ->
          if intent_waited_long_enough?(replica, intent) do
            dispatch_actuator(
              action,
              decision,
              nil,
              intent,
              server,
              replica,
              artifact,
              project_by_id,
              tag: "loop-dead initiate"
            )
          end

        true ->
          :ok
      end
    end
  end

  defp maybe_dispatch(_decision, _swap_attempt, _intent, _server, _replica, _artifact, _project_by_id), do: :ok

  defp dispatch_actuator(action, decision, swap_attempt, intent, server, replica, artifact, project_by_id, opts) do
    project = Map.get(project_by_id, intent.project_id)
    tag = Keyword.get(opts, :tag, "dispatch")

    if project && server do
      # B-104: same ctx shape as Reconciler.Loop.build_actuator_ctx —
      # `swap_attempt` included so SwapBook.invoke_one's :swap_reap_old
      # previous-version guard and the health-check grace window work.
      ctx = %{
        project: project,
        server: server,
        intent: intent,
        replica: replica,
        artifact: artifact,
        swap_attempt: swap_attempt,
        # B-410: SwapBook keys the open-attempt on placement_name. This shadow
        # path enumerates per replica_servers → the rolling "default" placement
        # (full composition enumeration rides the B-397 cutover).
        placement_name: "default",
        decision: %{
          decision
          | swap_target_version: swap_attempt && swap_attempt.target_version
        }
      }

      # B-104 fix 1: dispatch through the shared SwapBook so a
      # ShadowRun-driven swap leaves the same SwapAttempt audit trail
      # the Loop writes (manifest §4 invariant 6, playbook R15). Before
      # this, a ShadowRun-initiated swap was invisible to the swap state
      # machine: no phased health check, no haproxy gate, no drain.
      #
      # B-1462 steps 1–2 (CP-02/CP-03): dispatch through the shared
      # Reconciler.Dispatch boundary — this fallback previously called
      # SwapBook.invoke_one DIRECTLY with no advisory lock, so a fallback
      # dispatch could run concurrently with a reactive Loop dispatch of
      # the same pair. Both runners now contend on the same
      # placement-scoped fence (a row lease since B-5299), and the
      # catch-everything branches mean an :exit mid-dispatch records a
      # failed outcome instead of killing the whole Oban run (remaining
      # pairs unevaluated). Per-pair dispatch failures were always
      # non-fatal here; they stay non-fatal.
      case Dispatch.dispatch(action, ctx, via: "fallback:#{tag}") do
        {:not_attempted, _reason} ->
          # The fence is held (the Loop or another fallback is dispatching this
          # placement) or an apply_config is already in flight (B-2023) —
          # nothing to do; the next tick re-evaluates.
          :ok

        {:ok, outcome, error_msg} ->
          case outcome do
            :ok ->
              Logger.warning("ReconcilerShadowRun #{tag}: #{action} for #{server.name} (#{project.slug}) succeeded")

            :failed ->
              Logger.warning(
                "ReconcilerShadowRun #{tag}: #{action} for #{server.name} (#{project.slug}) failed: #{inspect(error_msg)}"
              )
          end

        {:failed, msg} ->
          Logger.warning(
            "ReconcilerShadowRun #{tag}: #{action} for #{server.name} (#{project.slug}) failed: #{inspect(msg)}"
          )
      end
    end
  end

  # True if the Loop process is not registered (dead or not started).
  defp loop_dead? do
    is_nil(Process.whereis(OpsCenter.ControlPlane.Reconciler.Loop))
  end

  # True if the intent has been actionable long enough that the Loop
  # should have initiated work but hasn't.
  #
  # Uses replica.last_apply_attempted_at as evidence of prior Loop activity.
  # This field is only stamped by bare-metal :apply_version calls — VM-strategy
  # projects never stamp it. So for VM projects, last_apply_attempted_at is
  # always nil, which means "Loop has never acted → initiate immediately."
  # For bare-metal projects, we apply a grace period: if the Loop successfully
  # dispatched apply_version recently, don't double-dispatch.
  defp intent_waited_long_enough?(replica, _intent) do
    now = DateTime.utc_now()

    case replica && replica.last_apply_attempted_at do
      nil ->
        true

      last_attempt ->
        DateTime.diff(now, last_attempt, :millisecond) > @loop_dead_initiate_threshold_ms
    end
  end

  defp log_summary(decisions) do
    counts = Enum.frequencies_by(decisions, & &1.decision)

    Logger.info(
      "ReconcilerShadowRun: " <>
        Enum.map_join(counts, " ", fn {k, v} -> "#{k}=#{v}" end)
    )
  end

  defp safe_read(query_or_module) do
    case SafeRead.read(query_or_module, authorize?: false) do
      {:ok, results} ->
        results

      {:error, reason} ->
        Logger.warning("ReconcilerShadowRun: read degraded: #{inspect(reason)}")
        []
    end
  end
end

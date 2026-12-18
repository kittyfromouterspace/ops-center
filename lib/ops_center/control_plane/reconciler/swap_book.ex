defmodule OpsCenter.ControlPlane.Reconciler.SwapBook do
  @moduledoc """
  Shared swap bookkeeping for BOTH reconciler dispatch paths (B-104).

  Until 2026-06-07 only `Reconciler.Loop` wrote `SwapAttempt` rows. The
  B-014 authoritative dispatch in `ReconcilerShadowRun` invoked the same
  actuator primitives but skipped the bookkeeping entirely — a
  ShadowRun-initiated swap was structurally invisible to the swap state
  machine: no phased health check, no `swap_wait_haproxy` gate, no drain,
  no audit trail (the 2026-06-07 example_app deploy converged with zero
  `swap_attempts` rows). Manifest §4 invariant 6 + playbook R15.

  This module is the single writer of `SwapAttempt` columns (R9: the
  writer is the bookkeeping module, not the call site). Both
  `Reconciler.Loop.invoke_actuator/2` and
  `ReconcilerShadowRun.dispatch_actuator/9` call:

    * `ensure_attempt_open/2` — open the SwapAttempt row BEFORE a
      `:swap_start_new` dispatch (B-111). A Fusebox start error does
      not imply the VM didn't start; without a pre-opened row an
      ambiguous-outcome dispatch (RPC timeout, slow boot, fusebox
      restart mid-call) let the heartbeat flip `observed_version` and
      the next tick declare `:converged` — a swap with no health gate,
      no haproxy gate, no drain, and no audit row.
    * `invoke_one/3` — dispatch ONE actuator primitive for a decision,
      including the `:swap_reap_old` previous-version guard (refuse to
      reap when bookkeeping lost the real old version) and the
      `:swap_rollback` target selection. Before B-104 the ShadowRun had
      its own dispatch table that passed the *target* hash to
      `swap_reap` on `:swap_reap_old` — it would have reaped the NEW
      VM during a stale-swap rescue.
    * `record_outcome/4` — stamp `last_apply_attempted_at` for
      `:apply_*` and advance/create/end the `SwapAttempt` row for the
      phased-swap actions. Never raises or exits: bookkeeping failure
      must not kill a control loop (manifest §5.1 #9 spirit).

  ## Context contract

  Every function taking a `ctx` expects the actuator context shape
  (`Actuator.ctx`) **plus** `:swap_attempt` (the open `SwapAttempt`
  row or nil) and `:intent` — both needed for the health-check grace
  window and the phase-advance rules.
  """

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Jobs.SwapReapWorker

  require Ash.Query
  require Logger

  ## Actuator dispatch — one primitive per call

  @doc """
  Dispatch one actuator callback for `action`. Returns
  `{:ok, nil} | {:failed, message}`.

  `:swap_wait_haproxy` maps to `swap_haproxy_converge` (B-028).
  `:swap_reap_old` and `:swap_rollback` map to the same Fusebox
  primitive (`stop_vm_for_version`) but differ in WHICH hash they
  pass: the OLD `previous_version` vs the NEW (failed) target.

  B-445 §D10: `:swap_reap_old` — and ONLY `:swap_reap_old` — is handed to
  `OpsCenter.Jobs.SwapReapWorker` rather than actuated inline, so the swap
  converges without waiting on cleanup that blocks nothing traffic-side.
  The other four actions routed through `swap_reap` stay synchronous
  because each needs its outcome in the same breath as its dispatch:
  `:swap_rollback` is stopping a known-bad VM, `:recreate_app_dead` /
  `:recreate_app_verdict` ARE the remediation the next tick depends on,
  and `:unplace`'s success deletes the `ReplicaState` row in
  `record_outcome/4`.
  """
  def invoke_one(actuator, :swap_wait_haproxy, ctx) do
    normalize(actuator.swap_haproxy_converge(ctx))
  end

  def invoke_one(actuator, :swap_reap_old, ctx) do
    # B-050: read previous_version from SwapAttempt (single source of truth
    # post-B-012), not from the removed ReplicaState.swap_old_version column.
    # Guard: refuse to reap when previous_version is nil or equals target —
    # the swap bookkeeping has lost the real old version (e.g. TOCTOU race
    # during self-deploy where the heartbeat already reported the new hash
    # before the swap row was created).
    previous = ctx.swap_attempt && ctx.swap_attempt.previous_version
    target = ctx.swap_attempt && ctx.swap_attempt.target_version

    if is_nil(previous) or previous == target do
      Logger.warning(
        "swap_reap_old: refusing to reap — previous_version=#{inspect(previous)} target_version=#{inspect(target)} project=#{ctx.project.slug} server=#{ctx.server.name}"
      )

      # Return :ok so the phase advances to :idle and the attempt ends
      # as :converged. The old VM won't be stopped, but the swap
      # bookkeeping is already corrupted — the old VM will be caught by
      # the orphan reaper (B-050 fix 4) or the next swap cycle.
      {:ok, nil}
    else
      reap_old(actuator, ctx, previous)
    end
  end

  def invoke_one(actuator, :swap_rollback, ctx) do
    case swap_target(ctx) do
      nil -> {:ok, nil}
      new_hash -> normalize(actuator.swap_reap(ctx, new_hash))
    end
  end

  # B-337: self-heal a kernel-up-but-app-dead replica by STOPPING the dead VM
  # (at its observed_version — the hash currently running, which equals desired
  # since the decider only reaches :recreate_app_dead from the converged branch).
  # We deliberately do not start a replacement here: the next reconciler tick
  # sees the VM gone (replica :down + heartbeat stale → observed-missing) and
  # runs the ordinary cold-start/swap_start_new path, which mints a FRESH
  # boot-token — exactly the manual `fusebox-ctl stop` → reconciler-recreate
  # recovery that fixed the 2026-06-19 third_app/fourth_app outage, now automatic. Stop is
  # idempotent (a missing VM → :ok), so a redundant re-dispatch is harmless.
  def invoke_one(actuator, :recreate_app_dead, ctx) do
    case ctx.decision && ctx.decision.observed_version do
      hash when is_binary(hash) -> normalize(actuator.swap_reap(ctx, hash))
      _ -> {:ok, nil}
    end
  end

  # B-396 (manifest §1.7 / §5.1 #32c): unplace = stop the VM whose placement was
  # removed, at its observed_version (the hash currently running on the off-set
  # server). Identical actuation to :recreate_app_dead — reuse stop_vm_for_version
  # (idempotent: a missing VM → :ok). The terminal ReplicaState cleanup is in
  # record_outcome/4 (a successful stop removes the row so the next tick sees no
  # VM → :await_heartbeat, instead of re-deciding :unplace).
  def invoke_one(actuator, :unplace, ctx) do
    case ctx.decision && ctx.decision.observed_version do
      hash when is_binary(hash) -> normalize(actuator.swap_reap(ctx, hash))
      _ -> {:ok, nil}
    end
  end

  # B-610: verdict-driven recreate = STOP the wedged VM (at observed_version ==
  # desired, since the verdict only fires from the converged branch). Identical
  # actuation to :recreate_app_dead — reuse swap_reap (idempotent: missing VM →
  # :ok). The next tick sees the VM gone → cold-starts a fresh one with a fresh
  # boot-token. Unlike :unplace, the ReplicaState row is NOT deleted (record_outcome
  # only removes it for :unplace), so the recreate converges like app-dead recovery.
  def invoke_one(actuator, :recreate_app_verdict, ctx) do
    case ctx.decision && ctx.decision.observed_version do
      hash when is_binary(hash) -> normalize(actuator.swap_reap(ctx, hash))
      _ -> {:ok, nil}
    end
  end

  def invoke_one(actuator, action, ctx), do: normalize(apply(actuator, action, [ctx]))

  # B-445 §D10: the outgoing VM's stop is pure cleanup — it blocks nothing
  # traffic-side, yet it ran as a 30s-timeout RPC inside the actuation
  # transaction, holding an advisory lock and a pooled connection (14 of 292
  # dispatches failed over 7 days). Hand it to Oban and let the swap converge.
  #
  # FAILS CLOSED: if the enqueue itself fails there is no job to retry and the
  # attempt is about to end `:converged`, so the VM would leak with every
  # signal saying the swap succeeded. Reap inline instead — slower is fine,
  # silently-not-at-all is not.
  defp reap_old(actuator, ctx, previous) do
    if async_reap?() do
      case SwapReapWorker.enqueue(ctx, previous) do
        {:ok, _job} ->
          {:ok, nil}

        {:error, reason} ->
          Logger.warning(
            "SwapBook: async reap enqueue failed (#{inspect(reason)}) — reaping inline instead. " <>
              "project=#{ctx.project.slug} server=#{ctx.server.name}"
          )

          normalize(actuator.swap_reap(ctx, previous))
      end
    else
      normalize(actuator.swap_reap(ctx, previous))
    end
  end

  @doc "Whether `:swap_reap_old` is dispatched to Oban instead of inline (B-445 §D10)."
  def async_reap?, do: Application.get_env(:ops_center, :async_swap_reap, true)

  defp normalize(:ok), do: {:ok, nil}
  defp normalize({:error, reason}), do: {:failed, inspect(reason)}
  defp normalize(other), do: {:failed, "unexpected return: #{inspect(other)}"}

  defp swap_target(%{decision: %{swap_target_version: t}}) when is_binary(t), do: t
  defp swap_target(%{decision: %{desired_version: t}}) when is_binary(t), do: t
  defp swap_target(_), do: nil

  ## Pre-dispatch bookkeeping (B-111)

  @doc """
  Open the SwapAttempt row BEFORE the `:swap_start_new` dispatch.
  No-op when an attempt is already open (the idempotent retry tick)
  or for any other action.

  Until B-111, the row was created only by `record_outcome/4` on a
  **successful** dispatch — but a Fusebox `start_vm_for_version` error
  does not imply the VM didn't start (manifest §1.4: the kernel may
  disagree). During the 2026-06-07 B-103 rollout, ops_center an old host's
  dispatch returned `{:restart_failed, "beam.smp never appeared within
  30s"}` while the VM came up seconds later; the heartbeat flipped
  `observed_version` and the next tick declared `:converged` — a swap
  with no health gate, no haproxy gate, no drain, and no audit row
  (manifest §4 invariant 6). Same shape via a 90s RPC timeout on
  example_app's cold start the same morning.

  With the row opened first:

    * dispatch `:ok` → `record_outcome` advances it to
      `:swap_health_check_new` (unchanged net behavior);
    * dispatch failed/exit → `record_outcome` records the error on the
      now-existing row; phase stays `:swap_start_new`, so the next tick
      re-evaluates phase-driven — if the VM actually started, the
      idempotent retry returns `:ok` and the swap proceeds through the
      gates; if it didn't, the retry is a real retry.

  An attempt that never progresses is ended `:abandoned` by the B-013
  intent-stale path, or surfaced by `ConvergenceStuck`. The partial
  unique index guarantees no double-open; a create that loses the race
  is logged and swallowed (the winner's row is the shared state).

  Callers must invoke this OUTSIDE any transaction that wraps the
  dispatch — the row must not share fate with a dispatch that dies
  mid-transaction (the B-104 `dispatch_died` rollback path).
  """
  def ensure_attempt_open(:swap_start_new, ctx) do
    case fetch_open_swap_attempt(ctx.project.id, ctx.server.id, pn(ctx)) do
      nil ->
        target = next_phase_target(:swap_start_new, ctx)
        previous = ctx.replica && ctx.replica.observed_version

        case open_attempt(ctx.project.id, ctx.server.id, pn(ctx), target, previous) do
          {:ok, _attempt} ->
            :ok

          {:error, reason} ->
            Logger.warning("B-111 ensure_attempt_open :start failed: #{inspect(reason)}")
            :ok
        end

      _already_open ->
        :ok
    end
  catch
    kind, reason ->
      Logger.error("SwapBook.ensure_attempt_open #{kind}: #{inspect(reason)}")
      :ok
  end

  def ensure_attempt_open(_action, _ctx), do: :ok

  ## Outcome bookkeeping

  @doc """
  Record the outcome of one actuator dispatch.

    * `:apply_version` / `:apply_config` on `:ok` — stamp
      `ReplicaState.last_apply_attempted_at` so the in-flight guards
      (`bare_metal_in_flight?`, the B-089 apply_config debounce, and
      ShadowRun's `intent_waited_long_enough?`) suppress re-dispatch.
    * Phased-swap actions — advance / create / end the `SwapAttempt`
      row per manifest §3.4.1, or record the error on failure.

  Never raises or exits — bookkeeping failure is logged and swallowed;
  the actuator's idempotency means the next tick retries safely.
  """
  def record_outcome(action, outcome, error_msg, ctx) do
    if outcome == :ok and action in [:apply_version, :apply_config] do
      _ =
        ReplicaState.mark_apply_attempted(ctx.project.id, ctx.server.id, placement_name(ctx), authorize?: false)
    end

    # B-396: a successful :unplace stop is terminal — remove the ReplicaState row
    # so the next tick sees no VM (cold pair → :await_heartbeat "not placing")
    # instead of re-deciding :unplace forever. The row is heartbeat-owned, but
    # the VM is gone; if it somehow still posts, the next heartbeat recreates the
    # row and the reconciler tries again (self-correcting, §1.5).
    if outcome == :ok and action == :unplace, do: remove_unplaced_replica(ctx)

    advance_phase_on_outcome(action, outcome, error_msg, ctx)
  catch
    kind, reason ->
      Logger.error("SwapBook.record_outcome #{action} bookkeeping #{kind}: #{inspect(reason)}")

      :ok
  end

  # Map (action, outcome) → next swap_phase. Pure rules, no side
  # effects in the calculation; the phase write is one Ash call.
  defp advance_phase_on_outcome(action, :ok, _err, ctx) do
    case next_phase_on_ok(action, ctx) do
      nil ->
        :ok

      :idle ->
        # B-109: a :swap_reap_old / :swap_rollback dispatch succeeded —
        # the swap is OVER. End the attempt with the outcome of the
        # ACTION that completed, not the row's stale phase. The row's
        # phase never reaches :swap_reap_old (drain is timer-based:
        # expiry decides :swap_reap_old directly without persisting it),
        # so deriving the outcome from `phase` labeled every successful
        # swap in history :abandoned — 1931 abandoned@swap_drain rows in
        # 30 days, zero :converged ever. Manifest §4 invariant 6.
        end_open_attempt(ctx.project.id, ctx.server.id, pn(ctx), end_outcome(action))

      next ->
        target = next_phase_target(action, ctx)
        # B-050: pass the replica's observed_version at decision time as
        # previous_version so write_swap_attempt uses it instead of a fresh
        # DB read that may have already been overwritten by the new VM's
        # heartbeat (TOCTOU race during self-deploy).
        previous = ctx.replica && ctx.replica.observed_version

        advance_phase(ctx.project.id, ctx.server.id, pn(ctx), next,
          target_version: target,
          previous_version: previous
        )
    end
  end

  defp advance_phase_on_outcome(action, :failed, err_msg, ctx)
       when action in [:swap_start_new, :swap_health_check_new, :swap_wait_haproxy, :swap_reap_old, :swap_rollback] do
    # Record the error. For `:swap_health_check_new` failures, fall
    # back to `:swap_rollback` only after the per-project grace window
    # (`ProjectIntent.health_check_grace_seconds`) has elapsed. Within
    # the window we stay in `:swap_health_check_new` so the next tick
    # re-fires the 10s health_check_vm primitive — this is the retry
    # budget that lets heavyweight Phoenix apps actually finish
    # booting before we declare the swap a failure. Manifest §5.1 #1.
    # The example_app outage on 2026-05-12 was caused by the prior
    # contract here: one timeout → immediate rollback, 11 hours of
    # restart loop.
    record_swap_error(ctx.project.id, ctx.server.id, pn(ctx), err_msg)

    if action == :swap_health_check_new and health_check_grace_exhausted?(ctx) do
      target = next_phase_target(action, ctx)

      advance_phase(ctx.project.id, ctx.server.id, pn(ctx), :swap_rollback, target_version: target)
    end

    :ok
  end

  defp advance_phase_on_outcome(_action, _outcome, _err, _ctx), do: :ok

  # The outcome a completed terminal action implies. Anything else
  # reaching :idle is a bookkeeping anomaly — record it honestly.
  # (the `_ -> :abandoned` catch-all was unreachable: callers only pass the two
  # terminal actions above — Elixir 1.20's type system flags it)
  defp end_outcome(:swap_reap_old), do: :converged
  defp end_outcome(:swap_rollback), do: :rolled_back

  # Grace check delegates to the pure Reconciler helpers so the policy
  # lives next to the rest of the swap state machine. Returns true when
  # the replica entered `:swap_health_check_new` long enough ago that
  # the reconciler should give up and roll back.
  # Post-B-012: read elapsed time from the open SwapAttempt row.
  defp health_check_grace_exhausted?(%{swap_attempt: swap_attempt, intent: intent}) do
    grace = Reconciler.health_check_grace_seconds(%{intent: intent})

    elapsed =
      case swap_attempt do
        %{last_phase_at: %DateTime{} = ts} -> DateTime.diff(DateTime.utc_now(), ts, :second)
        _ -> :infinity
      end

    Reconciler.should_rollback_health_check?(elapsed, grace)
  end

  # Choosing the target_version to write into the SwapAttempt when
  # advancing phases. The 2026-05-03 doom loop happened because we always
  # preferred `ctx.decision.swap_target_version` (which was the STALE
  # residual from a previous swap that had idled out without
  # `:clear_swap_residuals` ever firing). Fix: when entering
  # :swap_start_new (the first phase of a NEW swap, i.e. transitioning
  # from :idle), forcibly use the current `desired_version`. Stale
  # residuals MUST NOT poison the new swap. For subsequent phases,
  # swap_target_version IS the authoritative target (it was just written
  # by :swap_start_new) — keep using it.
  defp next_phase_target(:swap_start_new, ctx) do
    # The phased swap is starting fresh. The only correct target is
    # current intent.desired_version. Anything in swap_target_version at
    # this moment is by definition residual from a past swap.
    ctx.decision.desired_version || ctx.decision.swap_target_version
  end

  defp next_phase_target(_action, ctx) do
    ctx.decision.swap_target_version || ctx.decision.desired_version
  end

  defp next_phase_on_ok(:swap_start_new, _ctx), do: :swap_health_check_new
  # B-278 #2 / B-141: http-less projects (`:heartbeat` health — build_agent,
  # example_app_ingest, example_app_build) have no HAProxy backend, so phase 3
  # (`:swap_wait_haproxy`) can never see a healthy flipped backend and the swap
  # never converges (and on a build host with no HAProxy it errors `:eacces` every
  # tick). Skip straight to the drain for them; the deriver also skips authoring
  # their backend (`syncable?`).
  defp next_phase_on_ok(:swap_health_check_new, ctx) do
    if http_less?(ctx), do: :swap_drain, else: :swap_wait_haproxy
  end

  defp next_phase_on_ok(:swap_wait_haproxy, _ctx), do: :swap_drain
  defp next_phase_on_ok(:swap_reap_old, _ctx), do: :idle
  defp next_phase_on_ok(:swap_rollback, _ctx), do: :idle
  defp next_phase_on_ok(_, _ctx), do: nil

  # A project with no inbound HTTP listener (`:heartbeat` health-check strategy,
  # B-126) gets no HAProxy backend — so it must skip the `:swap_wait_haproxy` gate.
  defp http_less?(%{project: %{health_check_strategy: s}}), do: s in [:heartbeat, "heartbeat"]
  defp http_less?(_), do: false

  @doc """
  Advance the swap bookkeeping for (project, server) to `next_phase`.
  Options: `:target_version`, `:previous_version`.

  Used directly by the Loop's `:swap_drain` timer-expiry path; every
  actuator-driven transition goes through `record_outcome/4`.
  """
  def advance_phase(project_id, server_id, placement_name, next_phase, opts) do
    target = Keyword.get(opts, :target_version)
    previous = Keyword.get(opts, :previous_version)

    # B-012: SwapAttempt is the single writer for in-flight swap state.
    write_swap_attempt(project_id, server_id, placement_name, next_phase, target, previous)
  end

  # B-410: the placement label for an actuator ctx — the SwapAttempt key gains a
  # placement dimension so a co-located pair swaps independently. Defaults to the
  # "default" sentinel for any ctx that predates the dimension (legacy callers /
  # tests) so bookkeeping never crashes on a missing key.
  defp pn(ctx), do: Map.get(ctx, :placement_name) || "default"

  # B-012: SwapAttempt is the single writer for in-flight swap
  # state (the legacy ReplicaState swap_* columns are no longer
  # written). The contract:
  #
  # * No open attempt + next_phase is a swap_* atom: CREATE a new row
  #   (this is the start of a swap). Set target_version, previous_version
  #   (snapshot of observed_version), phase, last_phase_at.
  # * Open attempt + next_phase is a swap_* atom: ADVANCE the row.
  # * Open attempt + next_phase == :idle: END the row, deriving the
  #   outcome from the prior phase (:swap_reap_old → :converged,
  #   :swap_rollback → :rolled_back, anything else → :abandoned).
  # * No open attempt + next_phase == :idle: no-op (already at terminal).
  #
  # Errors are logged with :warning — anything load-bearing here is
  # already captured by SwapAttempt's partial unique index (refuses
  # double-open) and the actuator's idempotency (retries on next tick).
  defp write_swap_attempt(project_id, server_id, placement_name, next_phase, target_version, previous_version) do
    open_attempt = fetch_open_swap_attempt(project_id, server_id, placement_name)

    case {open_attempt, next_phase} do
      {nil, :idle} ->
        # Terminal-to-terminal — nothing to record.
        :ok

      {nil, phase} when phase in [:swap_start_new, :swap_health_check_new] ->
        # B-050: prefer the passed-in previous_version (the observed_version
        # at decision time) to avoid a TOCTOU race during self-deploy where
        # the heartbeat already reports the new version before the swap row
        # is created. Fall back to a DB read only when no value was passed.
        previous_version =
          if is_nil(previous_version) do
            case fetch_replica(project_id, server_id, placement_name) do
              %{observed_version: v} -> v
              _ -> nil
            end
          else
            previous_version
          end

        # The :start action seeds phase=:swap_start_new; immediately
        # advance to the requested phase if it's something else.
        case open_attempt(project_id, server_id, placement_name, target_version, previous_version) do
          {:ok, attempt} ->
            if phase != :swap_start_new do
              attempt
              |> Ash.Changeset.for_update(:advance_phase, %{phase: phase}, authorize?: false)
              |> Ash.update(authorize?: false)
            end

            :ok

          {:error, reason} ->
            Logger.warning("B-012 write_swap_attempt :start failed: #{inspect(reason)}")
            :ok
        end

      {%{phase: prior_phase} = attempt, :idle} ->
        # Legacy safety net — the success path ends attempts via
        # end_open_attempt/3 with the completed ACTION's outcome (B-109);
        # nothing routes :idle through here today. Deriving from the row
        # phase is unreliable for the reap case (phase never reaches
        # :swap_reap_old, see B-109), kept only so an unexpected caller
        # degrades to a recorded outcome instead of a crash.
        outcome =
          case prior_phase do
            :swap_reap_old -> :converged
            :swap_rollback -> :rolled_back
            _ -> :abandoned
          end

        case attempt
             |> Ash.Changeset.for_update(:end_attempt, %{outcome: outcome}, authorize?: false)
             |> Ash.update(authorize?: false) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("B-012 write_swap_attempt :end_attempt failed: #{inspect(reason)}")

            :ok
        end

      {attempt, phase} when is_atom(phase) ->
        case attempt
             |> Ash.Changeset.for_update(:advance_phase, %{phase: phase}, authorize?: false)
             |> Ash.update(authorize?: false) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("B-012 write_swap_attempt :advance_phase failed: #{inspect(reason)}")

            :ok
        end

      _ ->
        :ok
    end
  end

  # Open a fresh SwapAttempt via the :start action (phase seeds to
  # :swap_start_new). Shared by ensure_attempt_open/2 (B-111
  # pre-dispatch) and write_swap_attempt/5 (the post-:ok safety net).
  defp open_attempt(project_id, server_id, placement_name, target_version, previous_version) do
    SwapAttempt
    |> Ash.Changeset.for_create(
      :start,
      %{
        project_id: project_id,
        server_id: server_id,
        placement_name: placement_name,
        target_version: target_version,
        target_config_hash: nil,
        previous_version: previous_version
      },
      authorize?: false
    )
    |> Ash.create(authorize?: false)
  end

  @doc """
  End the open SwapAttempt for (project, server) with `outcome`.
  No-op when no attempt is open (e.g. the swap was already abandoned
  by `Loop.maybe_clear_swap_residuals`, or never had a row — pre-B-104
  ShadowRun dispatches).
  """
  def end_open_attempt(project_id, server_id, placement_name, outcome) do
    case fetch_open_swap_attempt(project_id, server_id, placement_name) do
      %{} = attempt ->
        case attempt
             |> Ash.Changeset.for_update(:end_attempt, %{outcome: outcome}, authorize?: false)
             |> Ash.update(authorize?: false) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("B-109 end_open_attempt #{outcome} failed: #{inspect(reason)}")
            :ok
        end

      _ ->
        :ok
    end
  end

  @doc """
  Record a phase failure on the open SwapAttempt for (project, server).
  No-op when no attempt is open.
  """
  def record_swap_error(project_id, server_id, placement_name, msg) do
    case fetch_open_swap_attempt(project_id, server_id, placement_name) do
      %{} = attempt ->
        attempt
        |> Ash.Changeset.for_update(:record_error, %{error: msg || "unknown"}, authorize?: false)
        |> Ash.update(authorize?: false)
        |> case do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("SwapAttempt.record_error failed: #{inspect(reason)}")
        end

      _ ->
        :ok
    end
  end

  @doc """
  The open SwapAttempt row for this (project, server), or nil if no
  swap is in flight. Uses the partial unique index
  `WHERE ended_at IS NULL` — there's at most one. Returns nil on any
  DB error (SafeRead semantics) so callers degrade gracefully;
  manifest §1.5 self-healing.
  """
  def fetch_open_swap_attempt(project_id, server_id, placement_name) do
    query =
      Ash.Query.filter(
        SwapAttempt,
        project_id == ^project_id and server_id == ^server_id and
          placement_name == ^placement_name and is_nil(ended_at)
      )

    case SafeRead.read_one(query, authorize?: false) do
      {:ok, attempt} -> attempt
      _ -> nil
    end
  end

  # B-396: best-effort delete of the stopped replica's row after a successful
  # :unplace. Never raises (record_outcome's catch covers it anyway).
  defp remove_unplaced_replica(%{replica: %{} = replica}) do
    case Ash.destroy(replica, authorize?: false) do
      :ok ->
        :ok

      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("B-396 unplace: ReplicaState cleanup failed: #{inspect(reason)}")
    end
  end

  defp remove_unplaced_replica(_ctx), do: :ok

  defp fetch_replica(project_id, server_id, placement_name) do
    query =
      Ash.Query.filter(
        ReplicaState,
        project_id == ^project_id and server_id == ^server_id and
          placement_name == ^placement_name
      )

    case SafeRead.read_one(query, authorize?: false) do
      {:ok, replica} -> replica
      _ -> nil
    end
  end

  # B-2023: the placement whose replica row gets the apply stamp.
  @spec placement_name(map()) :: String.t()
  defp placement_name(ctx), do: Map.get(ctx, :placement_name) || "default"
end

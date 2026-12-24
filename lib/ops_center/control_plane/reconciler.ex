defmodule OpsCenter.ControlPlane.Reconciler do
  @moduledoc """
  Pure decision function for the declarative control loop.

  Given the *desired* state (`ProjectIntent`), the artifact catalog
  (`BuildArtifact` rows for the project), and the *observed* state for
  one replica (`ReplicaState`), `evaluate/1` returns a `Decision` —
  what should happen for that replica right now.

  This module has **no side effects**. It does not start, stop, or
  restart anything. The caller (a shadow runner during shadow mode, the
  per-replica GenServer once we cut over) is responsible for *acting*
  on the decision — or, in shadow mode, just logging it.

  Decision atoms:

    * `:no_intent` — there is no `ProjectIntent` for this project. The
      reconciler does nothing; intents are created externally
      (backfill, webhook, operator UI).
    * `:paused` — `intent.paused == true`. Operator has frozen the
      reconciler for this project (incident, debugging, manual ops).
    * `:await_artifact` — `intent.desired_version` is set but the
      corresponding `BuildArtifact` is not yet `:ready` (still building,
      failed, or doesn't exist). Build pipeline must finish before we
      can act.
    * `:await_heartbeat` — replica is `:unknown` and has never
      reported. We don't know what's running; we wait rather than risk
      restarting a healthy VM.
    * `:converged` — observed matches desired in both version and
      config_hash, and health is `:ok`. Nothing to do.
    * `:unplace` — a live replica runs on a server that is no longer in
      `intent.replica_servers` (manifest §1.7 / §5.1 #32c). The VM should
      be drained + removed; the symmetric counterpart to cold-start
      placement. The Loop holds it as `:await_unplace_safe` if removing it
      would strand the project, and gates actuation behind its own flag.
    * `:apply_version` — observed version != desired version. The VM
      should be (re)launched with the desired artifact.
    * `:apply_config` — version matches but `observed_config_hash !=
      desired_config_hash`. The VM should be restarted with the new
      env (no rebuild needed).
    * `:bare_metal_in_flight` — version/config drift exists, but no
      heartbeat timestamped after `replica.last_apply_attempted_at` has
      arrived yet. Suppresses re-firing `:apply_version` for bare-metal
      hosts and `:apply_config` for VM projects while the target is
      restarting. Clears when a post-attempt heartbeat is observed
      (proving convergence) or a 5-minute hard timeout expires as a
      safety valve. B-027 fix #4, extended for B-089.
    * `:swap_start_new` — VM-strategy version drift, replica is
      `:idle` (no swap in flight). Phase 1: actuator calls
      `Fusebox.start_vm_for_version`. Sets `swap_phase` to
      `:swap_start_new` and `swap_target_version` to
      `intent.desired_version`.
    * `:swap_health_check_new` — phase 2 of the swap. Probes
      `/health` on the named new VM via Fusebox. On `:ok` advances
      to `:swap_wait_haproxy`; on `:error` advances to
      `:swap_rollback`.
    * `:swap_wait_haproxy` — phase 3. Actuator calls
      `Fusebox.ControlPlane.haproxy_converge/3` to atomically update
      HAProxy to the new VM's backend IP. The reconciler holds in this
      phase until the actuator confirms success — so the old VM stays
      alive if HAProxy cannot be updated (B-028 atomicity gate).
    * `:swap_drain` — phase 4. Fixed cool-down so HAProxy stops
      sending new requests to the old backend and in-flight
      requests finish. Advances to `:swap_reap_old` after
      `@swap_drain_seconds`.
    * `:swap_reap_old` — phase 5. Stops the OLD VM via Fusebox,
      then advances to `:idle`.
    * `:swap_rollback` — terminal-on-error. Reaps the NEW VM (the
      old one is still serving), then advances to `:idle`. The
      reconciler will re-issue `:swap_start_new` on the next tick
      since drift remains; any persistent failure is visible as
      `last_swap_error`.

  Order of precedence: `:no_intent` > `:paused` > `:await_artifact` >
  `:bare_metal_in_flight` > swap-in-flight (`:swap_*` based on
  `swap_phase`) > `:unplace` (live replica off the desired set) >
  cold-start > `:swap_start_new` (phase=idle and version drift) >
  `:apply_config` > `:await_heartbeat` > `:converged`.

  Once a swap is in flight (`swap_phase != :idle`), the next swap
  decision is fully determined by `swap_phase` — version-drift
  evaluation is skipped until the swap returns to `:idle`. This
  keeps the swap state machine deterministic even if
  `desired_version` changes mid-swap.

  See `docs/future-architecture.md`.
  """

  alias OpsCenter.ControlPlane.Composition
  alias OpsCenter.ControlPlane.ReplicaCpu
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState

  # Hard timeout for the bare-metal in-flight guard — only reached when
  # the host is so sick that no heartbeat arrives at all. 5 minutes
  # covers worst-case Fusebox restart under heavy VM recovery load.
  # The primary check is heartbeat-based (see bare_metal_in_flight?/2);
  # this is the safety valve. B-027 fix #4.
  @bare_metal_hard_timeout_seconds 300

  # `:swap_drain` advances to `:swap_reap_old` after this many seconds
  # so HAProxy stops sending new requests to the old backend and
  # in-flight requests have time to finish. Conservative; HAProxy's
  # default `default-server inter 5000 fall 2` puts a backend out of
  # rotation in ≤10s once it stops receiving. Keep this >= that.
  @swap_drain_seconds 15

  # B-387: for `:drain_when_idle` projects, the max wall-clock the reconciler
  # holds `:swap_reap_old` waiting for the outgoing VM to report `drain_safe`
  # (it pauses heavy work + finishes in-flight). Must exceed the longest
  # legitimate in-flight job; past this the swap force-reaps (interrupting the
  # job, which is idempotent + re-enqueued) so a stuck/misconfigured guest can't
  # hold a swap forever.
  #
  # B-637: was a hardcoded 9000s (2h) — far too long as a terminator. Live
  # 2026-07-16 showed the 2h purpose (a never-idle indexer) was largely a MYTH:
  # the queues were idle and the real stick was orphaned attempts (now cleaned
  # fast by the B-638 swap-ledger Converger). So this drops to a saner default
  # and is now tunable via `MAX_DRAIN_SECONDS` (config `:max_drain_seconds`) —
  # raise it fleet-wide for a workload with genuinely long (>30min) drains. A
  # per-project `ProjectIntent.max_drain_seconds` override + outgoing-liveness
  # short-circuit (reap-now when the OUTGOING VM is version-confirmed gone, so a
  # legitimate long drain is never force-killed) are increment 2.
  @max_drain_default_seconds 3_600

  # `:swap_health_check_new` retry budget. The per-tick `health_check_vm`
  # primitive has a 10s timeout (manifest §3.4). The grace below is the
  # total wall-clock window the reconciler keeps retrying that primitive
  # before falling back to `:swap_rollback`. Sized for a heavyweight
  # Phoenix boot (e.g. example_app's ~46s startup with 23 boot-bundle
  # secrets + WebAuthn validation + DB-pool warmup). Per-project
  # `ProjectIntent.health_check_grace_seconds` overrides this default.
  # The 2026-05-12 example_app outage was caused by 10s being the hard
  # ceiling — every cycle's health_check_vm timeout immediately tripped
  # `:swap_rollback`, then the next tick re-fired `:swap_start_new`.
  # See manifest §5.1 #1.
  @swap_health_check_grace_default_seconds 90

  # B-229 #4: default deploy-coalesce quiet-window. After `desired_version`
  # changes, the reconciler holds the swap START for this long so a burst of
  # rapid pushes (each promoting a new artifact) collapses into fewer swaps
  # instead of N back-to-back swaps — each swap is a 503-risk window. A push
  # within the window restamps `desired_version_set_at` and resets the clock.
  # Per-project override on `ProjectIntent.deploy_coalesce_seconds` (0 disables);
  # global override via `config :ops_center, :deploy_coalesce_seconds`.
  #
  # 2026-07-11 (leading-edge): the coalesce is now leading-edge, not a pure
  # trailing-edge debounce. The FIRST swap of a burst — a replica that has been
  # quiet for at least one window (`at_burst_leading_edge?`) — fires immediately;
  # only mid-burst swaps (a swap already dispatched < window ago) are held. This
  # kills the old cost where an ISOLATED deploy still sat in `:await_deploy_settle`
  # for the full window despite there being no burst to collapse. The grace period
  # AFTER the first deploy is provided by B-428's swap rate-limit below, which is
  # leading-edge by construction (nil/old `last_apply_attempted_at` never holds).
  #
  # 2026-06-26: raised 60→180. 60s was too short to absorb a burst of rapid
  # `main` pushes whose builds promote minutes apart: each promotion outside the
  # window started its own swap, and a swap every ~85s on the example_app workers
  # meant the `:drain_when_idle` reap gate never engaged (`:swap_wait_idle`
  # fired 0× in 4h) — in-flight parse/ingest jobs were hard-killed mid-run.
  # 180s collapses sub-3-min bursts into one swap. Long-running worker projects
  # whose jobs exceed this (example_app ingest/parse, ~5-min parses) carry a
  # larger per-project override so the swap START waits out the in-flight job.
  @deploy_coalesce_default_seconds 180

  # B-428 (EPIC B-426): swap rate-limit / staleness cap. The coalesce above is a
  # DEBOUNCE (waits for quiet) — under continuous push velocity (an agentic fleet)
  # it never settles, so promotions ~build-duration apart each trigger their own
  # swap. This caps swap CADENCE: a (project, server) starts a new VERSION swap at
  # most once per this interval; within it, version-drift HOLDS
  # (`:await_swap_ratelimit`) and batches, then swaps to the LATEST ready artifact.
  # Bounds thrash (≤1 swap/interval) AND lag (≤interval behind HEAD). Only bites
  # under frequent swaps (last apply within the interval) — an isolated deploy
  # (last apply long ago) is unaffected, so normal deploys keep today's behaviour.
  # Reference clock = `ReplicaState.last_apply_attempted_at` (stamped by
  # `SwapBook.record_outcome` on every swap dispatch); frozen while holding, so the
  # hold self-releases once the interval elapses. Per-project override on
  # `ProjectIntent.max_swap_interval_seconds` (0 disables) then global config then
  # this default.
  @max_swap_interval_default_seconds 600

  # When a replica's `last_heartbeat_at` is older than this AND its
  # health is already `:down` (HeartbeatWatchdog flipped it), the VM
  # is gone for real — `Fusebox.HeartbeatPump` would be reporting
  # otherwise. Treat `observed_version` as stale so the reconciler
  # avoids redeploying healthy VMs whose heartbeat pipe went quiet
  # during an ops_center restart. Threshold matches the watchdog window
  # (60s doubled from 30s) for tolerance during deployment windows.
  @stale_heartbeat_seconds 60

  # B-284: how long the IN-VM app heartbeat (`app_last_heartbeat_at`) may lapse
  # before the reconciler refuses to declare `:converged`. The Fusebox host pump
  # keeps `last_heartbeat_at` (and `health=ok`) fresh whenever the firecracker VM
  # is up — even if the app inside died (start_app failed mid-migrate; crash
  # loop), so version+config+pump-health "match" while the app serves nothing.
  # Requiring a recent in-VM post closes that false-converge. Generous (the
  # in-VM sender posts every few seconds; 240s is many missed beats) so a busy
  # but live app never flaps. Only enforced when the replica has EVER posted an
  # in-VM heartbeat (see app_heartbeat_stale?/1) — pump-only projects are exempt.
  @app_heartbeat_stale_seconds 240

  # B-337: how long the in-VM app heartbeat may lapse on a kernel-up replica
  # (observed == desired, pump health=ok) before the reconciler stops merely
  # waiting and SELF-HEALS by recreating the VM. Between @app_heartbeat_stale_seconds
  # (240s — stop lying :converged, B-284) and this threshold the decision stays
  # `:await_heartbeat` (a transient app blip recovers on its own); past this the
  # app is genuinely dead (crash loop, or a boot that died in the config provider
  # before `heart` — the 2026-06-19 third_app/fourth_app deaths that then sat dead for 3 DAYS
  # because nothing recreated them) and we recreate. Well clear of any swap window
  # (this branch is only reached in the converged steady state, no swap in flight)
  # so it never races a legitimate deploy/migrate.
  @app_dead_recreate_seconds 600

  # B-982: how old the HOST's app-liveness attestation may be and still count as
  # evidence about NOW. fusebox probes every 30 s and the pump posts every 10 s,
  # so a healthy host refreshes this roughly every 30 s; 180 s tolerates several
  # missed ticks without the veto flapping, while guaranteeing a prober that has
  # stopped entirely stops vetoing within three minutes — far inside the 600 s
  # `@app_dead_recreate_seconds` window, so a genuinely dead app is still
  # recreated on schedule. fusebox applies its OWN freshness bound before
  # sending, so both ends have to agree the reading is current.
  @app_probe_max_age_seconds 180

  # B-512: the app-dead-recreate threshold for a `:heartbeat`-strategy PLACEMENT
  # (the composed indexers — ingest/build/parse). B-474 blanket-exempted these
  # from app-death detection because (a) the recreate mis-targeted the co-located
  # web VM and (b) a busy indexer's app clock can lag while alive. (a) is fixed
  # (swap_reap is now placement-scoped), so we re-admit them — but at a MUCH
  # longer window than the 600s VM/http threshold, far beyond any legitimate
  # reindex heartbeat gap, and only while the VM/pump heartbeat is FRESH (the
  # host proving the node is up → the app crashed, not the node). 2026-07-09:
  # ingest/build/parse crashed on a DB-connect storm and sat dead ~90 min because
  # nothing recreated them (queues stalled). Runtime-overridable; the whole path
  # is gated by `:heartbeat_app_liveness_recovery` (default on).
  @heartbeat_app_dead_seconds 1200

  # B-610: a (re)applied VM must run steadily for at least this long before its
  # in-VM verdict can condemn it — a universal boot-grace so a fresh VM is never
  # recreated mid-warmup (the B-474 boot-loop defense, generalized to the verdict
  # path). Keyed off `last_apply_attempted_at`.
  @verdict_boot_grace_seconds 300

  # B-746: how long an owned queue's oldest available job must sit before a
  # `stalled` verdict is CONDEMNING rather than merely interesting.
  #
  # The in-VM verdict reports `stalled: true` as a boolean, but the underlying
  # `oldest_available_age_s` varies enormously, and until now any value
  # condemned. The 2026-07-27 soak of every `:recreate_app_verdict` ever
  # emitted (188, all example_app/a compute host, four bursts) showed a 6x spread:
  #
  #   2026-07-15  oldest available 1010-1130s  — 17-19 min; plausibly a real wedge
  #   2026-07-27  oldest available  177- 207s  — 3 min; cleared on its own
  #
  # Every burst self-resolved without intervention, so authoritative actuation
  # would have been 0-for-4 on true positives. A few minutes of backlog on a
  # busy indexer is normal load, not a wedge a VM recreate should clear.
  #
  # 900s sits above the observed benign band and below the observed suspicious
  # one. It is a first cut from four data points, deliberately runtime-tunable,
  # and expected to move once more evidence lands — do not read it as settled.
  #
  # `producers_ok == false` is NOT gated by this: an unqueryable producer is a
  # different failure with no duration attached.
  @verdict_stall_condemn_seconds 900

  # B-733: how long the reconciler will hold a recreate swap waiting for the
  # sidecar builder to go idle.
  #
  # Bounded on purpose. build_agent is the one project whose work never
  # reliably stops — a continuously-pushed fleet keeps it building — so an
  # unbounded quiesce would mean build_agent could never deploy at all, which
  # is a worse failure than a killed build (B-574 is the same trap on
  # drain_when_idle: a never-idle indexer's drain sticks forever).
  #
  # Past the cap we proceed with the swap and accept the interrupted build:
  # B-714's cache_heal now discards the truncated artifacts, and the killed
  # build's row is failed by StaleBuildReaper and re-queued. The cap trades a
  # rare interrupted build for a guaranteed-deployable builder.
  #
  # Measured against `desired_version_set_at`, so the clock starts when the new
  # version was requested rather than when we first noticed.
  #
  # B-1209: raised 1800 -> 3600 s on 2026-10-26. The longest build in the prior
  # 14 days ran 2746 s (example_app), so 30 minutes still let a self-deploy kill a
  # build that had started just before it. 60 minutes covers that with margin
  # and stays under StaleBuildReaper's 90-minute zombie bound.
  @build_quiesce_max_seconds 3600

  defmodule Decision do
    @moduledoc false
    defstruct [
      :decision,
      :reason,
      :desired_version,
      :observed_version,
      :desired_config_hash,
      :observed_config_hash,
      :health,
      :swap_phase,
      :swap_target_version,
      :last_swap_error,
      metadata: %{}
    ]

    @type t :: %__MODULE__{
            decision: atom(),
            reason: String.t() | nil,
            desired_version: String.t() | nil,
            observed_version: String.t() | nil,
            desired_config_hash: String.t() | nil,
            observed_config_hash: String.t() | nil,
            health: atom() | nil,
            swap_phase: atom() | nil,
            swap_target_version: String.t() | nil,
            last_swap_error: String.t() | nil,
            metadata: map()
          }
  end

  @type input :: %{
          optional(:swap_attempt) => OpsCenter.Domain.SwapAttempt.t() | nil,
          intent: ProjectIntent.t() | nil,
          replica: ReplicaState.t() | nil,
          artifact: BuildArtifact.t() | nil,
          server_name: String.t(),
          project: Project.t() | nil
        }

  @doc """
  Evaluate one (project, server) replica. Returns a `Decision` struct.

  `input` is a map of pre-loaded rows so this stays pure (no DB access
  inside). The caller assembles the inputs in whatever way makes sense
  (Oban worker, GenServer, test fixture).
  """
  @spec evaluate(input) :: Decision.t()
  def evaluate(%{intent: nil} = ctx) do
    decide(ctx, :no_intent, "no ProjectIntent for project")
  end

  def evaluate(%{intent: %{paused: true}} = ctx) do
    decide(ctx, :paused, "intent.paused == true")
  end

  def evaluate(%{intent: intent, artifact: artifact} = ctx) when not is_nil(intent.desired_version) do
    cond do
      is_nil(artifact) ->
        decide(
          ctx,
          :await_artifact,
          "no BuildArtifact row for desired_version #{short(intent.desired_version)}"
        )

      artifact.status != :ready ->
        decide(
          ctx,
          :await_artifact,
          "BuildArtifact #{short(intent.desired_version)} status=#{artifact.status}"
        )

      true ->
        evaluate_with_ready_artifact(ctx)
    end
  end

  def evaluate(%{intent: %{desired_version: nil}} = ctx) do
    # Intent exists but desired_version not yet set — typical for a project
    # whose first webhook hasn't fired yet, or whose first BuildArtifact
    # hasn't reached :ready. Treat as awaiting the first push. Acts the
    # same as :await_artifact for the dashboard.
    decide(ctx, :await_artifact, "intent.desired_version is nil")
  end

  defp evaluate_with_ready_artifact(%{intent: intent, replica: replica} = ctx) do
    cond do
      # B-013: intent-first precedence. If the open swap attempt is
      # targeting a version that doesn't match the current intent,
      # abandon it cleanly. The Loop's `maybe_clear_swap_residuals`
      # ends the attempt with `:abandoned` when it sees `:converged`,
      # and the next tick re-evaluates drift against fresh intent.
      #
      # Without this, a stale swap (e.g. from a prior intent that was
      # superseded during deploy) locks the replica onto the wrong
      # target — exactly the 2026-05-03 cascade pattern.
      #
      # `swap_phase_for/1` reads from `ctx.swap_attempt` only —
      # `:idle` when no attempt is in flight. This branch is checked
      # BEFORE the cold-replica branches (B-172): an in-flight first
      # placement has an open attempt but no ReplicaState row until the
      # new VM's first heartbeat, and must follow the phase machinery,
      # not re-dispatch phase 1 every tick. `evaluate_swap_phase/2`
      # reads only `ctx.swap_attempt`, so a nil replica is safe here.
      swap_phase_for(ctx, replica) != :idle ->
        if intent_stale?(ctx) do
          decide(
            ctx,
            :converged,
            "abandoning stale swap: attempt target=#{short(ctx.swap_attempt.target_version)} != desired=#{short(intent.desired_version)}"
          )
        else
          evaluate_swap_phase(ctx, replica)
        end

      # B-396 (manifest §1.7 / §5.1 #32c): unplace. A LIVE replica on a server
      # that is no longer in the desired set (`intent.replica_servers`) should be
      # drained + removed — the symmetric counterpart to cold-start placement
      # (which CREATES a VM for a desired server with none). Without this a
      # replica dropped from `replica_servers` is declared `:converged` and runs
      # forever (the "removal has no path" gap §1.7 names). Checked AFTER the
      # in-flight-swap branch (a swap finishes before we tear down) and BEFORE
      # cold-start (a cold pair has no VM to remove → the cold branch's existing
      # `:await_heartbeat` "not placing" still applies). The Loop applies the
      # peer-protection hold (`:await_unplace_safe`) so we never strand a project,
      # and gates actuation behind its own shadow flag.
      not server_in_intent?(ctx) and not cold_replica?(replica) ->
        decide(
          ctx,
          :unplace,
          "server #{ctx[:server_name]} not in intent.replica_servers but a live replica exists — draining + removing"
        )

      # B-172: cold-start placement. A replica that has never run (no
      # ReplicaState row, or an empty seeded row) on a server the intent
      # names gets PLACED, not awaited — a ReplicaState row is only ever
      # created by a heartbeat, and a heartbeat needs a running VM, so
      # `:await_heartbeat` here was a chicken-and-egg deadlock (the
      # 2026-06-12 a compute host canary needed a hand-seeded row). The artifact
      # is already known `:ready` (caller guard), so this cannot thrash
      # before a build. Pairs NOT in `intent.replica_servers` (e.g. a
      # leftover ReplicaState being evaluated after a server was removed)
      # keep the old await behavior — placement stays intent-gated.
      cold_replica?(replica) ->
        cond do
          not server_in_intent?(ctx) ->
            decide(
              ctx,
              :await_heartbeat,
              "no live replica and server not in intent.replica_servers — not placing"
            )

          vm_strategy?(ctx) ->
            decide(
              ctx,
              :swap_start_new,
              "cold start (B-172): no replica on this server yet — placing #{short(intent.desired_version)}"
            )

          true ->
            decide(
              ctx,
              :apply_version,
              "cold start (B-172): no replica on this server yet — applying #{short(intent.desired_version)}"
            )
        end

      # Manifest §1.5 (self-healing): if the watchdog has marked the
      # replica `:down` AND no heartbeat has landed for >90s, the VM
      # is gone. Without this branch we'd loop on `:await_heartbeat`
      # because `observed_version` is still the (now-stale) hash that
      # was running before the VM died. Treat the replica as
      # observed-missing and dispatch a fresh swap (or single-shot
      # apply for bare-metal). Respect the bare-metal cool-down so
      # we don't race a Fusebox self-restart.
      replica.health == :down and heartbeat_stale?(replica) ->
        reason =
          "replica :down + heartbeat stale #{seconds_since(replica.last_heartbeat_at)}s — treating observed as missing"

        cond do
          bare_metal_in_flight?(ctx, replica) ->
            decide(
              ctx,
              :bare_metal_in_flight,
              "bare-metal apply_version in flight (last attempt #{seconds_since(replica.last_apply_attempted_at)}s ago); awaiting heartbeat"
            )

          vm_strategy?(ctx) ->
            # B-122 #4 — host-truth gate. A stale GUEST heartbeat is not proof
            # the VM is gone. If the HOST (fusebox) confirms the firecracker VM
            # is still running (`:host_vm_running` pre-loaded into ctx by the
            # Loop for :down replicas), do NOT recreate-swap it — that kills a
            # live VM, and mid-swap the ~80s boot gap re-triggers this very
            # branch → the 2026-06-08 build_agent flap loop. Await the guest
            # heartbeat's recovery instead. Host says gone / unknown (fail-safe
            # nil/false, incl. RPC failure) → swap as before, preserving
            # self-healing of a genuinely-dead VM.
            cond do
              Map.get(ctx, :host_vm_running) == true ->
                decide(
                  ctx,
                  :await_heartbeat,
                  "host confirms VM running; guest heartbeat stale #{seconds_since(replica.last_heartbeat_at)}s — awaiting app recovery, not swapping (B-122 #4)"
                )

              # B-122 #1 — reaper exclusion. The builder (persistent sidecar)
              # has a fresh in-flight build; compile CPU likely starved the
              # heartbeat. Recreate-swapping now kills the build and churns the
              # sidecar. Await the heartbeat instead. A *stale* build row does
              # not reach here (Loop only sets this true for a fresh one), so a
              # genuinely-dead builder still heals.
              Map.get(ctx, :build_in_flight) == true ->
                decide(
                  ctx,
                  :await_heartbeat,
                  "builder has a fresh in-flight build; guest heartbeat stale #{seconds_since(replica.last_heartbeat_at)}s — not reaping mid-build (B-122 #1)"
                )

              true ->
                decide(ctx, :swap_start_new, reason)
            end

          true ->
            decide(ctx, :apply_version, reason)
        end

      replica.observed_version != intent.desired_version ->
        cond do
          bare_metal_in_flight?(ctx, replica) ->
            decide(
              ctx,
              :bare_metal_in_flight,
              "bare-metal apply_version in flight (last attempt #{seconds_since(replica.last_apply_attempted_at)}s ago); awaiting heartbeat"
            )

          # B-229 #4 + leading-edge (2026-07-11): deploy-coalesce. desired_version
          # changed within the quiet-window AND this replica already swapped
          # recently (mid-burst) — hold the swap START so a burst of rapid pushes
          # collapses into fewer swaps instead of N back-to-back (each a 503-risk
          # window). The FIRST swap of a burst is NOT held: `at_burst_leading_edge?`
          # lets a lone/first deploy fire immediately, so an isolated deploy no
          # longer eats the full window for nothing; B-428's swap rate-limit below
          # then provides the grace period AFTER that first deploy. The next push
          # restamps desired_version_set_at and resets the clock; the 30s periodic
          # tick re-evaluates. Only the routine idle→swap drift is gated — the
          # :down/cold-start self-heal paths above are never delayed.
          vm_strategy?(ctx) and within_coalesce_window?(ctx) and
              not at_burst_leading_edge?(ctx) ->
            decide(
              ctx,
              :await_deploy_settle,
              "deploy coalesce: desired_version set #{seconds_since(intent.desired_version_set_at)}s ago " <>
                "(< #{deploy_coalesce_seconds(ctx)}s), last swap #{seconds_since(replica.last_apply_attempted_at)}s ago " <>
                "— coalescing mid-burst pushes"
            )

          # B-428: swap rate-limit. Past the coalesce window, but the last swap
          # for this replica was less than max_swap_interval ago — hold so a
          # continuously-pushed project swaps at most once per interval (to the
          # latest artifact) instead of once per build-paced promotion. The clock
          # (last_apply_attempted_at) is frozen while holding (no dispatch), so
          # this self-releases once the interval elapses; the swap then targets
          # whatever desired_version is by then. Only the routine idle→swap drift
          # is rate-limited — :down/cold-start self-heal above is never delayed.
          vm_strategy?(ctx) and within_swap_ratelimit?(ctx) ->
            decide(
              ctx,
              :await_swap_ratelimit,
              "swap rate-limit: last swap #{seconds_since(replica.last_apply_attempted_at)}s ago " <>
                "(< #{max_swap_interval_seconds(ctx)}s) — batching to ≤1 swap/interval (desired=#{short(intent.desired_version)})"
            )

          # B-733: quiesce the builder before a RECREATE swap.
          #
          # A sidecar project (build_agent) cannot run blue-green — the
          # single-writer cache zvol (B-057) can only attach to one VM — so its
          # swap stops the old VM outright. With a build in flight that kills a
          # `mix compile` mid-write, which is what leaves 0-byte .beam files in
          # the shared cache and, on 2026-07-26, a `schema_migrations` lock held
          # by a session whose client was gone.
          #
          # B-122 #1 already refused this on the `:down` self-heal path; a normal
          # version deploy never consulted it. Hold instead, and let the build
          # finish — the swap is not urgent, the truncated cache is expensive.
          recreate_swap_project?(ctx) and Map.get(ctx, :build_in_flight) == true and
              not build_quiesce_expired?(ctx) ->
            decide(
              ctx,
              :await_build_quiesce,
              "build in flight on the sidecar builder — holding the recreate swap so the " <>
                "compile is not killed mid-write (waited #{seconds_since(intent.desired_version_set_at)}s " <>
                "of #{build_quiesce_max_seconds()}s; desired=#{short(intent.desired_version)})"
            )

          # VM-strategy projects start a phased swap. Bare-metal keeps
          # the legacy single-shot apply_version_bare_metal path until
          # the swap state machine grows a bare-metal variant.
          vm_strategy?(ctx) ->
            decide(
              ctx,
              :swap_start_new,
              "version drift (idle→swap): observed=#{short(replica.observed_version)} != desired=#{short(intent.desired_version)}"
            )

          true ->
            decide(
              ctx,
              :apply_version,
              "version drift: observed=#{short(replica.observed_version)} != desired=#{short(intent.desired_version)}"
            )
        end

      not is_nil(intent.desired_config_hash) and
        not is_nil(replica.observed_config_hash) and
          replica.observed_config_hash != intent.desired_config_hash ->
        # B-8: a scheduled retry after a failed migrate/restart (the Loop's
        # `apply_retry`) passes the in-flight hold: the app is down and will not
        # heartbeat, so waiting out the 300 s window is pure downtime.
        retry = ctx[:apply_retry]

        if is_nil(retry) and apply_config_in_flight?(replica) do
          decide(
            ctx,
            :bare_metal_in_flight,
            "apply_config in flight (last attempt #{seconds_since(replica.last_apply_attempted_at)}s ago); awaiting heartbeat"
          )
        else
          ctx
          |> decide(
            :apply_config,
            "config drift: observed=#{short(replica.observed_config_hash)} != desired=#{short(intent.desired_config_hash)}" <>
              if(retry, do: " (B-8: retry #{retry} after a failed restart)", else: "")
          )
          |> with_apply_retry(retry)
        end

      # B-015: identity-divergence means the BEAM running in the VM has a
      # different artifact hex than the image Fusebox loaded. Treat this as
      # swap-required — the VM is running cached/stale state and must be
      # replaced with a fresh one from the correct image.
      replica.health == :divergent ->
        reason = "identity divergence: vm_name hex does not match observed_version hex (B-015)"

        if vm_strategy?(ctx) do
          decide(ctx, :swap_start_new, reason)
        else
          decide(ctx, :apply_version, reason)
        end

      replica.health != :ok ->
        decide(ctx, :await_heartbeat, "version matches but health=#{replica.health}")

      heartbeat_stale?(replica) ->
        decide(
          ctx,
          :await_heartbeat,
          "observed matches desired but heartbeat stale #{seconds_since(replica.last_heartbeat_at)}s — waiting"
        )

      # B-284 / B-337 / 2026-06-25: don't accept pump-only health as converged for
      # an app that isn't actually up. The Fusebox pump flips observed_version as
      # soon as the VM's kernel + pump are alive — BEFORE (or without) the app
      # binding its HTTP endpoint. The in-VM app heartbeat (app_last_heartbeat_at,
      # written ONLY by the guest HeartbeatSender, never the pump) is the real
      # "the app actually started" signal. Two failure shapes:
      #
      #   * app clock present but STALE → the app started then died (crash loop,
      #     OOM, config-provider death) while version+config+pump "match" — B-284.
      #     Self-heal by recreating past the recreate threshold (B-337), else await.
      #   * app clock NIL on an HTTP project → the app NEVER started (e.g. hung in
      #     migrate and never bound :4000 — the 2026-06-25 exampleapp outage). It is
      #     NOT "pump-only"; counting it converged lets the swap reap the last
      #     serving VM → the edge 503s while the heartbeat reports :ok. Hold it as
      #     :await_heartbeat (the swap keeps the old VM serving; a failed swap
      #     retries / self-heals). NON-HTTP projects (build/parse/ingest,
      #     :heartbeat strategy) legitimately converge pump-only (B-126) and keep
      #     the nil-app-clock exemption.
      app_health_unconfirmed?(ctx, replica) ->
        cond do
          # B-982: the host says otherwise, so we do not get to call this death.
          #
          # Everything below judges ONE field, `app_last_heartbeat_at`, written
          # only by the guest's in-VM HeartbeatSender. That sender posts to
          # `https://ops-center.example.org`, and every guest image pins that name to
          # its own host's fc-bridge gateway (`echo "$GATEWAY ops-center.example.org"
          # >> /etc/hosts`, B-078). One HAProxy backend, no fallback, shared by
          # every VM on the host. Break it and all of them fall silent in the
          # same second — which is not evidence that any of them died. On
          # 2026-08-07 it read as six dead applications on a compute host and stopped
          # all six healthy ones inside twenty seconds.
          #
          # `Fusebox.AppLivenessProbe` asks the same question from the host, down
          # the fc-bridge, touching no HAProxy and no DNS, and reports the answer
          # on the pump heartbeat — which already bypasses the edge (B-142). A
          # fresh `ok` from there is direct evidence the app is serving, gathered
          # over a path the guest's own beat cannot use.
          #
          # STRICTLY A REFUTATION. It cannot assert death (a negative or absent
          # reading falls through to exactly the pre-B-982 branches below), it
          # cannot produce `:converged`, and it does not touch B-284's
          # false-converge guard. The guest heartbeat remains the sole positive
          # authority on liveness; this only denies us the right to kill a VM we
          # have just been told is answering.
          #
          # It also does NOT mean everything is fine — a missing guest heartbeat
          # while the app serves means the reporting path is broken, so this is a
          # HOLD that `Monitoring.Rules.RecreateSuppressed` alerts on, not a
          # convergence.
          #
          # Complements B-978's `:await_reporting_path` rather than duplicating
          # it: that gate reads the host's HAProxy and therefore fails open on
          # several hosts, which have no queryable socket. This one reads no
          # HAProxy at all and works on every host class.
          vm_strategy?(ctx) and app_dead_recreate_due?(replica) and
              host_attests_app_alive?(replica) ->
            decide(
              ctx,
              :await_app_attested,
              "in-VM heartbeat stale #{seconds_since(replica.app_last_heartbeat_at)}s, but the " <>
                "HOST probed this VM directly #{seconds_since(Map.get(replica, :app_probe_at))}s ago and the " <>
                "app ANSWERED. Absent heartbeat here means the reporting path is broken, not that " <>
                "the app is dead — refusing to recreate a serving VM (B-982, manifest §1.6)"
            )

          # B-337: app started then died, past the recreate threshold → SELF-HEAL.
          # The Loop stops the dead VM; the next tick's drift detection (:down +
          # stale → observed-missing) starts a fresh VM with a fresh boot-token,
          # on the SAME desired_version (a pin is never moved). VM-strategy only;
          # peer-protection + one-at-a-time via the Loop's apply_app_dead_guard/3.
          vm_strategy?(ctx) and app_dead_recreate_due?(replica) ->
            decide(
              ctx,
              :recreate_app_dead,
              "kernel-up but app dead: in-VM heartbeat stale " <>
                "#{seconds_since(replica.app_last_heartbeat_at)}s (> #{@app_dead_recreate_seconds}s) — " <>
                "recreating the VM (B-337)"
            )

          is_nil(replica.app_last_heartbeat_at) ->
            decide(
              ctx,
              :await_heartbeat,
              "HTTP project: pump up + version/config match but the app never posted an in-VM " <>
                "heartbeat — endpoint not serving (e.g. hung in migrate, exampleapp 2026-06-25). " <>
                "Holding, NOT converging — the old VM keeps serving."
            )

          true ->
            decide(
              ctx,
              :await_heartbeat,
              "version+config+pump-health match but in-VM app heartbeat stale " <>
                "#{seconds_since(replica.app_last_heartbeat_at)}s — pump may be masking a dead app (B-284)"
            )
        end

      # B-610: the replica is version+config+health converged AND heartbeating
      # fine, but its in-VM VERDICT (B-608/B-618) reports an app-side wedge the
      # beat can't see (mode B): a stalled indexer (owned backlog aged past the
      # B-618 dwell, nothing executing) or an unqueryable Oban producer, WHILE the
      # DB is reachable. A VM recreate clears that; a dead DB would not, so
      # db_ok=false is excluded (same reasoning as B-609 remediation_action). The
      # in-VM watchdog (B-609) is the FIRST line — the reconciler is the backstop
      # for when it's disabled or didn't clear the wedge. Fires only past a
      # boot-grace so a freshly-applied VM is never condemned mid-warmup (B-474).
      #
      # SHADOW/observe-only for now: `:recreate_app_verdict` is NOT registered as
      # an actuator action, so the Loop logs+persists it (like :await_heartbeat)
      # but never acts. Actuation is a later increment behind its own mode flag.
      app_verdict_recreate_due?(replica) ->
        decide(
          ctx,
          :recreate_app_verdict,
          "kernel-up + heartbeating but in-VM verdict app-side wedged " <>
            "(#{verdict_wedge_reason(replica)}, db up) — recreate-worthy (B-610, observe-only)"
        )

      true ->
        decide(ctx, :converged, "version + config + health all match")
    end
  end

  # True when the in-VM app health is NOT confirmed for this replica:
  #   - the app clock is present but stale (B-284 — the app started then died), OR
  #   - the app clock is NIL on an HTTP project (the app never started —
  #     2026-06-25). Non-HTTP (:heartbeat) projects are pump-only by design and a
  #     nil app clock is normal for them, so they stay exempt.
  #
  # B-474 exempted a `:heartbeat`-strategy PLACEMENT (a composed http-less indexer
  # — ingest/build/parse, surfaced as :heartbeat via `Placements.effective_project`,
  # B-397) from BOTH branches, because its app clock can freeze while the node is
  # fine AND the recreate mis-targeted the co-located web VM (boot-looped
  # example_app web@s4, 2026-07-06).
  #
  # B-512 NARROWS that exemption. The mis-target is fixed (swap_reap is now
  # placement-scoped), and a genuinely-dead indexer that sits dead forever stalls
  # the whole ingest→index pipeline (2026-07-09, ~90 min, queues frozen). So a
  # heartbeat placement is app-unconfirmed ONLY on the strong death signal —
  # `heartbeat_app_dead?`: a real (non-nil) app clock stale past
  # @heartbeat_app_dead_seconds (far beyond any legit reindex heartbeat gap) WHILE
  # the VM/pump heartbeat is fresh (node up → the app crashed, not the node lost).
  # The NIL-clock branch stays heartbeat-exempt (never posted → pump-only, normal).
  defp app_health_unconfirmed?(ctx, replica) do
    if heartbeat_placement?(ctx) do
      heartbeat_app_dead?(ctx, replica)
    else
      app_heartbeat_stale?(replica) or
        (http_project?(ctx) and is_nil(replica.app_last_heartbeat_at))
    end
  end

  # B-512 + B-654: the app-death signal for a heartbeat placement. A real app clock
  # stale past the (generous) threshold WHILE the pump heartbeat is fresh — AND the
  # app SELF-REPORTS a recreate-worthy wedge (`app_side_wedge_verdict?`). The verdict
  # requirement (B-654) is the fix for the 2026-07-19 a build host churn: a busy indexer
  # legitimately stops posting the in-VM heartbeat during a long index/parse job
  # (clock goes stale) while it is perfectly healthy (`app_status: :ok`, not stalled)
  # — clock-silence alone MUST NOT be read as death, or the reconciler recreates a
  # live indexer every few minutes (killing its in-flight job → B-648). Now it fires
  # only when the app itself reports `:degraded` + stalled/producers-down + db-up.
  # Both gates are runtime flags (disable instantly without a deploy).
  #
  # B-1546: the verdict cannot be the only way out. `app_status` rides the same
  # in-VM heartbeat as the clock, so an app that is KILLED (in-guest OOM, a boot
  # that dies in runtime.exs) freezes it at its last value — usually "ok" — and a
  # dead app can never report "degraded". With the B-654 gate alone that exempted
  # it from recovery for ever: example_app ingest/build/compute sat app-dead ~11h on
  # 2026-09-14, `app_status: "ok"`, never recreated. The host-charged CPU
  # (`ctx.app_cpu_cores`, pump-fed, so it survives the app's death) separates the
  # cases: busy placements measured 2.2-4.8 cores, the dead VMs 0.04-0.05. A clock
  # silent past the threshold AND an idle CPU is dead, whatever the frozen verdict
  # says. No CPU evidence (nil) fails closed to the B-654 behaviour.
  defp heartbeat_app_dead?(ctx, replica) do
    heartbeat_app_liveness_recovery_enabled?() and
      not is_nil(replica.app_last_heartbeat_at) and
      not heartbeat_stale?(replica) and
      seconds_since(replica.app_last_heartbeat_at) > heartbeat_app_dead_seconds() and
      (not heartbeat_recreate_requires_verdict?() or app_side_wedge_verdict?(replica) or
         ReplicaCpu.idle?(Map.get(ctx, :app_cpu_cores)))
  end

  @doc """
  B-1546: true when the decider needs `ctx.app_cpu_cores` for this replica — a
  heartbeat placement whose in-VM clock is already stale past the app-dead
  threshold while its pump is fresh. The Loop reads the CPU rate only then, so
  the healthy path never pays for the sample query.
  """
  def needs_app_cpu?(%{replica: %{app_last_heartbeat_at: %DateTime{} = ts} = replica} = ctx) do
    heartbeat_placement?(ctx) and not heartbeat_stale?(replica) and
      seconds_since(ts) > heartbeat_app_dead_seconds()
  end

  def needs_app_cpu?(_ctx), do: false

  defp heartbeat_app_liveness_recovery_enabled?,
    do: Application.get_env(:ops_center, :heartbeat_app_liveness_recovery, true)

  # B-654: default TRUE — a heartbeat-placement recreate requires a real in-VM wedge
  # verdict, not clock-silence. Flip to false to fall back to the legacy clock-only
  # behavior (the pre-B-654 misfire) if the verdict signal is ever untrustworthy.
  defp heartbeat_recreate_requires_verdict?,
    do: Application.get_env(:ops_center, :heartbeat_recreate_requires_verdict, true)

  defp heartbeat_app_dead_seconds,
    do: Application.get_env(:ops_center, :heartbeat_app_dead_seconds, @heartbeat_app_dead_seconds)

  # B-610: true when the replica's in-VM verdict is a recreate-worthy app-side
  # wedge past the boot-grace. Pure — reads only the persisted verdict fields.
  # Feature-gated for emission (`:verdict_recreate_detection`, default on) so it
  # can be silenced without a deploy; ACTUATION is separately gated (the atom is
  # not an actuator action yet). A nil app_status (node without the B-608
  # callback) → false, so a mixed fleet falls back to the clock-age paths.
  defp app_verdict_recreate_due?(replica) do
    verdict_recreate_detection_enabled?() and
      app_side_wedge_condemning?(replica) and
      verdict_boot_grace_elapsed?(replica)
  end

  # An app-side wedge a VM recreate can actually clear: the app self-reports
  # `:degraded` for a reason INSIDE the VM — a stalled indexer (B-618: owned
  # backlog aged past the dwell, nothing executing) or an Oban producer that
  # can't be queried — WHILE the DB is reachable. `db_ok == false` is excluded:
  # recreating the VM cannot fix an unreachable DB / exhausted leader (that is
  # the network/DB path, handled elsewhere). Mirrors B-609 remediation_action.
  # Liveness is jsonb → string keys (written by the in-VM heartbeat).
  defp app_side_wedge_verdict?(%{app_status: "degraded", liveness: liveness}) when is_map(liveness) do
    Map.get(liveness, "db_ok") == true and
      (Map.get(liveness, "stalled") == true or Map.get(liveness, "producers_ok") == false)
  end

  defp app_side_wedge_verdict?(_), do: false

  # B-746: the CONDEMNING form of the wedge verdict — `app_side_wedge_verdict?`
  # plus a stall old enough to act on. Used ONLY by the B-610 verdict-recreate
  # path.
  #
  # Deliberately NOT applied to `heartbeat_app_dead?` (B-654), which shares the
  # weaker predicate. There the app clock is ALREADY stale past 1200s and the
  # verdict is corroboration that the replica is genuinely wedged rather than a
  # busy indexer; requiring another 900s of queue age on top would make that
  # path strictly harder to fire and quietly weaken the fix for the 2026-07-09
  # incident (ingest/build/parse dead ~90 min because nothing recreated them).
  #
  # Two callers, two different questions: "is this replica wedged?" (B-654,
  # corroborating an already-damning clock) versus "is this wedge bad enough to
  # destroy a running VM over?" (B-610, acting on its own).
  defp app_side_wedge_condemning?(replica) do
    app_side_wedge_verdict?(replica) and
      case replica do
        # (the old `_ -> false` clause was unreachable: replica's liveness is
        # always a map here — Elixir 1.20's type system flags the fallthrough)
        %{liveness: liveness} when is_map(liveness) ->
          condemning_stall?(liveness) or Map.get(liveness, "producers_ok") == false
      end
  end

  # B-746: a `stalled` verdict only condemns once the backlog has aged past
  # `@verdict_stall_condemn_seconds`. Below that it is load, not a wedge.
  #
  # Fails CLOSED (does not condemn) when the age is missing or unparsable: an
  # unnecessary recreate is destructive and evidence-losing (B-594), while a
  # missed one is re-evaluated on the very next tick. Nil age with
  # `stalled: true` is a signal the in-VM side should be fixed, not a licence
  # to act.
  defp condemning_stall?(liveness) do
    Map.get(liveness, "stalled") == true and
      case stall_age_seconds(liveness) do
        age when is_number(age) -> age >= verdict_stall_condemn_seconds()
        _ -> false
      end
  end

  defp stall_age_seconds(liveness) do
    case Map.get(liveness, "oldest_available_age_s") do
      age when is_number(age) ->
        age

      age when is_binary(age) ->
        case Float.parse(age) do
          {parsed, _} -> parsed
          :error -> nil
        end

      _ ->
        nil
    end
  end

  # Human-readable wedge reason for the decision text.
  defp verdict_wedge_reason(%{liveness: liveness}) when is_map(liveness) do
    cond do
      Map.get(liveness, "stalled") == true ->
        # B-746: carry the threshold, so a decision says why this stall was
        # condemning. Reading the old reasons required knowing the cutoff by
        # heart — and the cutoff was "any value at all".
        "stalled: oldest available #{Map.get(liveness, "oldest_available_age_s")}s " <>
          "(condemn ≥ #{verdict_stall_condemn_seconds()}s)"

      Map.get(liveness, "producers_ok") == false ->
        "producers unqueryable"

      true ->
        "app_status degraded"
    end
  end

  defp verdict_wedge_reason(_), do: "app_status degraded"

  # B-474 boot-loop defense: never condemn a VM that was (re)applied within the
  # grace window — give it a full warmup before the verdict can act. A nil apply
  # clock means no recent apply (the VM has been running steadily) → grace passed.
  defp verdict_boot_grace_elapsed?(replica) do
    case Map.get(replica, :last_apply_attempted_at) do
      nil -> true
      t -> seconds_since(t) > @verdict_boot_grace_seconds
    end
  end

  defp verdict_recreate_detection_enabled?, do: Application.get_env(:ops_center, :verdict_recreate_detection, true)

  # B-733: a project whose swap MUST recreate rather than run blue-green.
  # Today that is exactly the sidecar-backed builder: the single-writer cache
  # zvol (B-057) cannot attach to two VMs, so the old one is stopped before the
  # new one starts, and there is no window in which the old drains while the
  # new serves. `rollout_strategy: :drain_when_idle` gates the REAP of an
  # already-replaced VM, which this path never reaches.
  defp recreate_swap_project?(%{project: %{sidecar_path: path}}) when is_binary(path), do: path != ""

  defp recreate_swap_project?(_), do: false

  # B-733: the quiesce hold is bounded. A nil `desired_version_set_at` (older
  # intents predate the column) reads as EXPIRED — fail open to the previous
  # behaviour rather than holding forever on missing data.
  defp build_quiesce_expired?(%{intent: %{desired_version_set_at: nil}}), do: true

  defp build_quiesce_expired?(%{intent: %{desired_version_set_at: set_at}}),
    do: seconds_since(set_at) >= build_quiesce_max_seconds()

  defp build_quiesce_expired?(_), do: true

  defp build_quiesce_max_seconds,
    do: Application.get_env(:ops_center, :build_quiesce_max_seconds, @build_quiesce_max_seconds)

  defp verdict_stall_condemn_seconds,
    do: Application.get_env(:ops_center, :verdict_stall_condemn_seconds, @verdict_stall_condemn_seconds)

  # B-474: an explicitly `:heartbeat`-strategy placement (the composed indexers).
  # nil strategy (bare-metal, plain projects) is NOT heartbeat here, so their
  # B-284 stale-clock death signal is preserved.
  defp heartbeat_placement?(%{project: %{health_check_strategy: s}}), do: s in [:heartbeat, "heartbeat"]

  defp heartbeat_placement?(_), do: false

  # An HTTP-serving project (web role) — its VMs bind an endpoint and post an in-VM
  # app heartbeat. The `:heartbeat` strategy (build/parse/ingest, B-126) is http-less.
  defp http_project?(%{project: %{health_check_strategy: strategy}}), do: strategy in [:http, "http"]

  defp http_project?(_), do: false

  # Phase-driven decision. The reconciler picks the next primitive
  # based on the open SwapAttempt's `phase` (B-012 path) or the
  # replica's legacy `swap_phase` column (transitional fallback). The
  # actuator is responsible for running that primitive, then advancing
  # the phase column / SwapAttempt row. Drain + wait_haproxy advance
  # on a wall-clock timer; everything else advances on actuator success.
  defp evaluate_swap_phase(ctx, replica) do
    phase = swap_phase_for(ctx, replica)
    elapsed = seconds_since_phase_for(ctx, replica)
    target = swap_target_for(ctx, replica)

    case phase do
      :swap_start_new ->
        # B-654 degenerate-swap guard: a DEGENERATE attempt (previous_version ==
        # target_version — a same-version recreate, nothing to swap from/reap to)
        # whose target is ALREADY the observed version has nothing left to do. Re-
        # dispatching it starts a DUPLICATE VM at the running hash → fusebox :timeout
        # → a permanently-stuck previous==target row SwapLedger can only sweep (the
        # 2026-07-19 a build host churn). CONVERGE instead (ends the attempt via
        # maybe_clear_swap_residuals). Gated on previous==target so a REAL swap
        # (old→new) whose new VM came up still walks the gates → reaps the OLD VM
        # (B-111), and a nil replica (in-flight first placement) keeps driving.
        # B-694: `and` requires a BOOLEAN on its left. The previous spelling
        # `((is_binary(target) and replica) && replica.observed_version == target) and …`
        # evaluated to `nil` for a COLD-START pair (binary target, nil replica) and
        # then raised BadBooleanError, crashing the whole Loop GenServer — for every
        # project, not just the one placing. Explicit nil check, same semantics:
        # converge only when a replica exists AND already observes the target.
        if is_binary(target) and not is_nil(replica) and replica.observed_version == target and
             degenerate_swap_attempt?(ctx, target) do
          decide(
            ctx,
            :converged,
            "swap_start_new target=#{short(target)} is degenerate (previous==target) and already observed — converging (B-654)"
          )
        else
          decide(
            ctx,
            :swap_start_new,
            "phase=swap_start_new target=#{short(target)}"
          )
        end

      :swap_health_check_new ->
        grace = health_check_grace_seconds(ctx)
        remaining = if is_integer(elapsed), do: max(grace - elapsed, 0), else: 0

        decide(
          ctx,
          :swap_health_check_new,
          "phase=swap_health_check_new target=#{short(target)} elapsed=#{elapsed}s grace=#{grace}s remaining=#{remaining}s"
        )

      :swap_wait_haproxy ->
        # B-028: active gate — the actuator calls Fusebox.haproxy_converge and
        # advances phase only after confirmation. The reconciler always fires
        # the :swap_wait_haproxy decision until the loop advances to :swap_drain.
        decide(
          ctx,
          :swap_wait_haproxy,
          "phase=swap_wait_haproxy target=#{short(target)} awaiting HAProxy convergence"
        )

      :swap_drain ->
        max_drain = max_drain_seconds()

        cond do
          elapsed < @swap_drain_seconds ->
            decide(
              ctx,
              :swap_drain,
              "phase=swap_drain draining for #{@swap_drain_seconds - elapsed}s more"
            )

          # B-387: `:drain_when_idle` holds the reap until the OUTGOING VM reports
          # `drain_safe` (it self-drained heavy work + finished in-flight). A pure
          # hold — `:swap_wait_idle` falls through the Loop's catch-all to a no-op,
          # the phase column stays `:swap_drain`, and the drain_safe heartbeat
          # re-triggers evaluation. Bounded by max_drain_seconds (force-reap, B-637).
          drain_when_idle?(ctx) and not drain_safe?(ctx) and elapsed < max_drain ->
            decide(
              ctx,
              :swap_wait_idle,
              "phase=swap_wait_idle awaiting drain_safe from outgoing VM (force-reap in #{max_drain - elapsed}s)"
            )

          drain_when_idle?(ctx) and not drain_safe?(ctx) ->
            decide(
              ctx,
              :swap_reap_old,
              "phase=swap_wait_idle max-drain #{max_drain}s elapsed → FORCE reap (in-flight job interrupted)"
            )

          true ->
            reason =
              if drain_when_idle?(ctx),
                do: "phase=swap_drain drain_safe → swap_reap_old",
                else: "phase=swap_drain expired → swap_reap_old"

            decide(ctx, :swap_reap_old, reason)
        end

      :swap_reap_old ->
        decide(
          ctx,
          :swap_reap_old,
          "phase=swap_reap_old target=#{short(target)}"
        )

      :swap_rollback ->
        decide(
          ctx,
          :swap_rollback,
          "phase=swap_rollback (health failed) reaping new VM target=#{short(target)}"
        )
    end
  end

  # Swap-state accessors. Read from `ctx.swap_attempt` (the single
  # source of truth post-B-012). Return `:idle` / `nil` / `:infinity`
  # for "no swap in flight." The `_replica` arg is kept on the
  # function signatures so callers don't have to know whether the
  # value comes from the attempt or somewhere else.

  # B-013: a swap attempt whose target_version doesn't match the
  # current intent's desired_version is stale — abandon it.
  defp intent_stale?(%{swap_attempt: %{target_version: tv}, intent: %{desired_version: dv}})
       when is_binary(tv) and is_binary(dv), do: tv != dv

  defp intent_stale?(_ctx), do: false

  defp swap_phase_for(%{swap_attempt: %{phase: phase}}, _replica) when is_atom(phase) and not is_nil(phase), do: phase

  defp swap_phase_for(_ctx, _replica), do: :idle

  defp swap_target_for(%{swap_attempt: %{target_version: t}}, _replica) when is_binary(t), do: t

  defp swap_target_for(%{intent: %{desired_version: target}}, _replica) when is_binary(target), do: target

  defp swap_target_for(_ctx, _replica), do: nil

  defp swap_error_for(%{swap_attempt: %{error: e}}, _replica) when not is_nil(e), do: e
  defp swap_error_for(_ctx, _replica), do: nil

  defp seconds_since_phase_for(%{swap_attempt: %{last_phase_at: %DateTime{} = ts}}, _replica),
    do: DateTime.diff(DateTime.utc_now(), ts, :second)

  defp seconds_since_phase_for(_ctx, _replica), do: :infinity

  # B-654: true when the open swap attempt is DEGENERATE — its previous_version ==
  # the target (a same-version recreate, nothing to swap from / reap to; the
  # SwapLedger `:degenerate` shape). A missing previous_version (an older row, or a
  # synthesized one) → false, so a swap we can't confirm degenerate keeps driving
  # its phases (never a false converge that skips the reap of a real old VM, B-111).
  defp degenerate_swap_attempt?(%{swap_attempt: %{previous_version: p}}, target) when is_binary(p) and is_binary(target),
    do: p == target

  defp degenerate_swap_attempt?(_ctx, _target), do: false

  @doc """
  How many seconds `:swap_health_check_new` is allowed to keep retrying
  before transitioning to `:swap_rollback`. Per-project override on
  `ProjectIntent.health_check_grace_seconds` wins; otherwise the
  reconciler default. Returns an integer.
  """
  @spec health_check_grace_seconds(map() | nil) :: pos_integer()
  def health_check_grace_seconds(%{intent: %{health_check_grace_seconds: n}}) when is_integer(n) and n > 0, do: n

  def health_check_grace_seconds(_), do: @swap_health_check_grace_default_seconds

  # B-387: this project's swap reaps only after the outgoing VM is idle.
  defp drain_when_idle?(%{project: %{rollout_strategy: :drain_when_idle}}), do: true
  defp drain_when_idle?(_), do: false

  # B-387: the outgoing VM has self-reported it finished in-flight heavy work.
  # The single per-(project,server) replica row carries the outgoing VM's
  # `drain_safe` (the new VM omits it, so it's never clobbered — see ReplicaState).
  defp drain_safe?(%{replica: %{drain_safe: true}}), do: true
  defp drain_safe?(_), do: false

  @doc """
  B-229 #4: deploy-coalesce quiet-window in seconds. Per-project override on
  `ProjectIntent.deploy_coalesce_seconds` wins (0 disables); then the global
  `config :ops_center, :deploy_coalesce_seconds`; then the module default.
  Returns a non-negative integer.
  """
  @spec deploy_coalesce_seconds(map() | nil) :: non_neg_integer()
  def deploy_coalesce_seconds(%{intent: %{deploy_coalesce_seconds: n}}) when is_integer(n) and n >= 0, do: n

  def deploy_coalesce_seconds(_),
    do: Application.get_env(:ops_center, :deploy_coalesce_seconds, @deploy_coalesce_default_seconds)

  @doc """
  B-637: the max wall-clock the reconciler holds a `:drain_when_idle` swap in
  `:swap_drain` awaiting `drain_safe` before force-reaping. Global tunable
  `config :ops_center, :max_drain_seconds` (env `MAX_DRAIN_SECONDS`), default
  `@max_drain_default_seconds`. Per-project override is increment 2.
  """
  @spec max_drain_seconds() :: pos_integer()
  def max_drain_seconds, do: Application.get_env(:ops_center, :max_drain_seconds, @max_drain_default_seconds)

  # True when `desired_version` changed within the coalesce window — the routine
  # version-drift swap should hold (`:await_deploy_settle`) so rapid pushes
  # collapse into one. Window 0, a missing intent, or a nil/legacy
  # `desired_version_set_at` (treated as "set long ago") all mean "don't hold".
  defp within_coalesce_window?(ctx) do
    window = deploy_coalesce_seconds(ctx)

    case ctx do
      %{intent: %{desired_version_set_at: %DateTime{} = set_at}} when window > 0 ->
        DateTime.diff(DateTime.utc_now(), set_at) < window

      _ ->
        false
    end
  end

  # Leading-edge escape for the coalesce debounce (2026-07-11). True when this is
  # the FIRST version swap of a burst — the replica has NOT swapped within the
  # coalesce window (or has never swapped: nil clock). At the leading edge the
  # debounce is skipped, so a lone/first deploy swaps immediately instead of
  # eating the full window for no benefit (there is no burst to collapse yet).
  # Subsequent swaps within the window still coalesce, and B-428's swap rate-limit
  # provides the grace period AFTER the first deploy. Reuses the same
  # `ReplicaState.last_apply_attempted_at` clock as the rate-limit so the two agree
  # on "quiet"; measured against the coalesce window — a swap older than one full
  # window means the previous burst has drained, so a new promotion is a fresh
  # burst's leading edge. Converts the coalesce from a trailing-edge debounce (which
  # penalised even isolated deploys with the full window) into leading-edge + grace.
  defp at_burst_leading_edge?(ctx) do
    window = deploy_coalesce_seconds(ctx)

    case ctx do
      %{replica: %{last_apply_attempted_at: %DateTime{} = at}} ->
        DateTime.diff(DateTime.utc_now(), at) >= window

      _ ->
        true
    end
  end

  @doc """
  B-428: swap rate-limit / staleness cap, in seconds. Per-project override on
  `ProjectIntent.max_swap_interval_seconds` (0 disables) wins; then the global
  `config :ops_center, :max_swap_interval_seconds`; then the module default.
  `Map.get` (not a struct match) so the per-project column is optional — until
  it exists, this resolves to the global/default. Returns a non-negative integer.
  """
  @spec max_swap_interval_seconds(map() | nil) :: non_neg_integer()
  def max_swap_interval_seconds(%{intent: intent}) when is_map(intent) do
    case Map.get(intent, :max_swap_interval_seconds) do
      n when is_integer(n) and n >= 0 -> n
      _ -> global_max_swap_interval()
    end
  end

  def max_swap_interval_seconds(_), do: global_max_swap_interval()

  defp global_max_swap_interval,
    do: Application.get_env(:ops_center, :max_swap_interval_seconds, @max_swap_interval_default_seconds)

  # True when the last swap/apply for this replica was within max_swap_interval —
  # hold the next version swap so cadence stays bounded under continuous pushes.
  # Window 0 disables. A nil last_apply_attempted_at (never swapped) never holds,
  # so a first deploy is not blocked. The clock is frozen while holding (no
  # dispatch bumps it), so the hold self-releases once the interval elapses.
  defp within_swap_ratelimit?(ctx) do
    interval = max_swap_interval_seconds(ctx)

    case ctx do
      %{replica: %{last_apply_attempted_at: %DateTime{} = at}} when interval > 0 ->
        DateTime.diff(DateTime.utc_now(), at) < interval

      _ ->
        false
    end
  end

  @doc """
  Decide whether a `:swap_health_check_new` failure should advance to
  `:swap_rollback` (grace exhausted) or keep retrying in place
  (still within grace). Pure — caller supplies the inputs.

  * `elapsed_seconds` — seconds since the replica entered
    `:swap_health_check_new` (i.e. `last_swap_phase_at`).
  * `grace_seconds` — total grace budget (see
    `health_check_grace_seconds/1`).

  Returns `true` when the reconciler should fall back to rollback.
  """
  @spec should_rollback_health_check?(non_neg_integer() | :infinity, pos_integer()) :: boolean()
  def should_rollback_health_check?(:infinity, _grace), do: true

  def should_rollback_health_check?(elapsed, grace) when is_integer(elapsed) and is_integer(grace) do
    elapsed >= grace
  end

  # Phased swap is only available for VM-strategy projects today; the
  # bare-metal branch (Fusebox itself) keeps the single-shot path in
  # `apply_version_bare_metal`. Default to VM-strategy for projects
  # whose `deploy_strategy` is unset to preserve current behavior.
  defp vm_strategy?(%{project: %{deploy_strategy: :bare_metal}}), do: false
  defp vm_strategy?(_), do: true

  # B-172: a replica that has never reported — no ReplicaState row at all,
  # or an empty row (seeded / reset) with neither an observed version nor a
  # health verdict. Anything that ever heartbeated has observed_version or
  # a non-:unknown health and is NOT cold.
  defp cold_replica?(nil), do: true

  defp cold_replica?(%{health: :unknown, observed_version: nil}), do: true

  defp cold_replica?(_replica), do: false

  # B-172 / B-396 step d: placement is gated on this server being in the project's
  # DESIRED set — `ProjectIntent.replica_servers` UNION the project's composition
  # servers (manifest §5.1 #32d). `server_name` is resolved by the Loop/ShadowRun
  # from the Server row (NOT from replica metadata — a cold pair has no replica).
  # An unknown/empty server_name fails closed: no placement. Composition-awareness
  # is byte-identical when the composition is empty (the prod default). Gates BOTH
  # cold-start (place a desired server) and `:unplace` (never tear down a desired
  # one) off the same set, so the two stay consistent.
  defp server_in_intent?(%{server_name: name, project: %{} = project} = ctx) when is_binary(name) and name != "" do
    if Composition.materialization_enabled?(project) do
      # B-410/B-397: PLACEMENT-granular. The old check (`desired_servers`, which
      # UNIONs `Composition.servers`) was server-granular — it admitted ANY
      # co-located placement on a composition server, so the undeclared
      # `(a build host, "default")` passed the cold-start gate (a build host hosts
      # build+parse) and spawned a phantom that `:unplace` could never reap.
      #
      # A (server, placement) is desired iff EITHER (a) the composition DECLARES
      # that exact triple, OR (b) it is the rolling `"default"` placement on a
      # server the intent's `replica_servers` still names. (b) keeps the web
      # default governed by `replica_servers` (the composition need not re-declare
      # it) WITHOUT re-admitting `Composition.servers` — so `(a build host,"default")`
      # (a build host ∉ replica_servers) is correctly NOT desired: cold-start refuses
      # it and a live stray is `:unplace`d. Byte-identical for a single-placement
      # project (its default IS in replica_servers).
      placement = placement_name(ctx)

      declared_placement?(project, name, placement) or
        (placement == "default" and name in replica_servers(ctx))
    else
      name in desired_servers(ctx)
    end
  end

  defp server_in_intent?(%{server_name: name} = ctx) when is_binary(name) and name != "" do
    name in desired_servers(ctx)
  end

  defp server_in_intent?(_ctx), do: false

  # The placement label for this evaluation unit. The Loop threads it explicitly
  # (a cold pair has no replica); fall back to the replica's own label, then the
  # "default" sentinel — so un-composed callers are byte-identical.
  defp placement_name(ctx) do
    ctx[:placement_name] || (ctx[:replica] && ctx.replica.placement_name) || "default"
  end

  # Whether the composition DECLARES this exact (server, placement) triple.
  defp declared_placement?(project, server_name, placement) do
    Enum.any?(Composition.expand(project), fn p ->
      p.server_name == server_name and p.name == placement
    end)
  end

  defp replica_servers(%{intent: %{replica_servers: s}}) when is_list(s), do: s
  defp replica_servers(_ctx), do: []

  # Desired server set for this (project) replica: replica_servers ∪ composition.
  # Pure (no DB) — composition servers come from `Composition.servers/1`, which
  # only reads `project.composition`.
  defp desired_servers(ctx) do
    replica_servers =
      case ctx do
        %{intent: %{replica_servers: s}} when is_list(s) -> s
        _ -> []
      end

    composition_servers =
      case ctx do
        %{project: %{} = project} -> Composition.servers(project)
        _ -> []
      end

    replica_servers ++ composition_servers
  end

  # `:bare_metal_in_flight` only applies to bare-metal projects. The
  # fixed 90s clock-based cool-down was replaced with an event-driven
  # check: re-firing is suppressed until a heartbeat timestamped AFTER
  # last_apply_attempted_at arrives, proving the host booted and
  # re-reported. Under load (VM recovery, cluster reconnection) the
  # actual convergence time routinely exceeded 90s — the 2026-05-25
  # incident documented 4 restart cycles in 9 minutes from the old
  # design. A 5-minute hard timeout fires as a safety valve when the
  # host is too sick to heartbeat at all. B-027 fix #4.
  defp bare_metal_in_flight?(
         %{project: %{deploy_strategy: :bare_metal}},
         %{last_apply_attempted_at: %DateTime{} = attempt_at} = replica
       ) do
    elapsed = DateTime.diff(DateTime.utc_now(), attempt_at, :second)

    if elapsed >= @bare_metal_hard_timeout_seconds do
      false
    else
      case replica.last_heartbeat_at do
        %DateTime{} = hb_at -> DateTime.before?(hb_at, attempt_at)
        nil -> true
      end
    end
  end

  defp bare_metal_in_flight?(_, _), do: false

  # `apply_config` may restart a VM when the env contains a sealed bundle
  # (build_agent is the concrete B-089 case). Do not re-dispatch while the
  # post-restart heartbeat has not arrived yet; otherwise config drift can
  # become a stop/start loop.
  defp apply_config_in_flight?(%{last_apply_attempted_at: %DateTime{} = attempt_at} = replica) do
    elapsed = DateTime.diff(DateTime.utc_now(), attempt_at, :second)

    if elapsed >= @bare_metal_hard_timeout_seconds do
      false
    else
      case replica.last_heartbeat_at do
        %DateTime{} = hb_at -> DateTime.before?(hb_at, attempt_at)
        nil -> true
      end
    end
  end

  defp apply_config_in_flight?(_), do: false

  defp with_apply_retry(decision, nil), do: decision

  defp with_apply_retry(%Decision{} = decision, retry),
    do: %{decision | metadata: Map.put(decision.metadata || %{}, :apply_retry, retry)}

  defp heartbeat_stale?(%{last_heartbeat_at: %DateTime{} = ts}),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) > @stale_heartbeat_seconds

  # No heartbeat ever recorded counts as stale — the watchdog already
  # treats `nil` as stale when promoting `:down`, so this matches.
  defp heartbeat_stale?(_), do: true

  # B-284: in-VM app heartbeat has lapsed past @app_heartbeat_stale_seconds.
  # Unlike heartbeat_stale?/1, a NIL clock is NOT stale here — it means the
  # replica has never posted an in-VM heartbeat (pump-only project), so the
  # no-false-converge guard is skipped and such a project can never be
  # deadlocked. Only a replica that HAS posted in-VM (non-nil) and then went
  # quiet trips this.
  defp app_heartbeat_stale?(%{app_last_heartbeat_at: %DateTime{} = ts}),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) > @app_heartbeat_stale_seconds

  defp app_heartbeat_stale?(_), do: false

  # B-337: the in-VM app heartbeat has lapsed past the (longer) recreate
  # threshold — long enough that a transient blip has been ruled out and the
  # app is genuinely dead. Same nil-is-not-stale rule as app_heartbeat_stale?/1
  # (a replica that never posted in-VM is pump-only, never recreated here).
  defp app_dead_recreate_due?(%{app_last_heartbeat_at: %DateTime{} = ts}),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) > @app_dead_recreate_seconds

  defp app_dead_recreate_due?(_), do: false

  # B-982: does the HOST currently attest that this VM's app is answering?
  #
  # Three conditions, all required, all deliberately strict — this predicate can
  # only ever SUPPRESS an action, so the cost of being wrong is a VM that should
  # have been recreated and wasn't, bounded by the `RecreateSuppressed` alert.
  #
  #   1. `"ok"` only. `"http_error"` (answered, but 5xx), `"unreachable"` and
  #      `"no_ip"` are NOT attestations of life — they leave the pre-B-982
  #      behaviour untouched, so an http-less placement (example_app
  #      ingest/build/parse, build_agent — they serve nothing on the health port
  #      by design, B-899) simply never attests and is judged exactly as before.
  #   2. RECENT. fusebox stops sending the field once its own cached reading
  #      ages past its freshness bound, so `app_probe_at` stops advancing and
  #      this lapses on its own within @app_probe_max_age_seconds. A wedged,
  #      crashed, or downgraded prober therefore cannot pin a stale "it's fine"
  #      over an app that has since died — the veto expires long before the 600 s
  #      recreate threshold would come round again.
  #   3. A runtime flag, so the whole mechanism can be switched off without a
  #      deploy if the attestation is ever found to be untrustworthy (the B-654
  #      pattern).
  #
  # Nil `app_probe_status` — an older fusebox, a disabled prober, a placement
  # that has never been probed — is false, i.e. no change from today.
  # `Map.get/2` rather than dot access on purpose: this pair of fields is newer
  # than several of the replica shapes that reach here, and a missing key must
  # read as "no attestation" — the safe direction — not raise inside the
  # decision function that decides whether to stop a production VM.
  defp host_attests_app_alive?(replica) do
    probe_at = Map.get(replica, :app_probe_at)

    app_probe_gate_enabled?() and
      Map.get(replica, :app_probe_status) == "ok" and
      match?(%DateTime{}, probe_at) and
      seconds_since(probe_at) <= app_probe_max_age_seconds()
  end

  defp app_probe_gate_enabled?, do: Application.get_env(:ops_center, :recreate_app_probe_gate, true)

  defp app_probe_max_age_seconds,
    do: Application.get_env(:ops_center, :app_probe_max_age_seconds, @app_probe_max_age_seconds)

  defp seconds_since(%DateTime{} = ts), do: DateTime.diff(DateTime.utc_now(), ts, :second)
  defp seconds_since(_), do: nil

  defp decide(ctx, decision, reason) do
    intent = ctx[:intent]
    replica = ctx[:replica]

    %Decision{
      decision: decision,
      reason: reason,
      desired_version: intent && intent.desired_version,
      observed_version: replica && replica.observed_version,
      desired_config_hash: intent && intent.desired_config_hash,
      observed_config_hash: replica && replica.observed_config_hash,
      health: replica_health(replica),
      # Default to :idle when no swap is in flight so the Loop's
      # cache key has a stable atom (not nil) — keeps the decision-cache
      # equality check predictable across "first heartbeat" boundaries.
      # Sources read in priority order from `ctx.swap_attempt` (B-012,
      # new path) then `replica.swap_*` (legacy fallback during the
      # transition).
      swap_phase: swap_phase_for(ctx, replica),
      swap_target_version: swap_target_for(ctx, replica),
      last_swap_error: swap_error_for(ctx, replica),
      metadata: %{server_name: ctx[:server_name]}
    }
  end

  defp replica_health(nil), do: :missing
  defp replica_health(%{health: h}), do: h

  defp short(nil), do: "—"
  defp short(s) when is_binary(s), do: String.slice(s, 0, 12)
end

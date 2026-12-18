defmodule OpsCenter.Domain.VmStartStep do
  @moduledoc """
  B-445 §A/§C9: an append-only timing series for the sub-steps of
  `Fusebox.ControlPlane.start_vm_for_version/4` — the one phase that
  actually costs anything in a swap.

  ## Why this table exists

  Measured 2026-07-28 over 7 days of converged swaps, per phase (p50 / p90):

      swap_start_new         143.3s / 380.3s   <- 85-90% of a healthy swap
      swap_wait_idle          28.2s / 446.8s
      swap_reap_old           13.9s / 380.0s   <- MISLEADING, see below
      swap_drain               3.6s /  14.9s
      swap_health_check_new    0.0s / 178.6s
      swap_wait_haproxy        0.0s /   4.7s

  **Correction 2026-07-29 — do not quote the `swap_reap_old` row as reap
  cost.** `swap_attempts.phase` never reaches `:swap_reap_old`: drain expiry
  decides the reap directly without persisting a phase, so 257 of 258
  converged attempts in the last 7 days record `swap_drain` and 1 records
  `swap_wait_haproxy`. Any phase-derived reading of "reap" therefore includes
  the drain that precedes it — and for example_app that drain is
  `drain_when_idle` waiting on the indexer, bounded by `max_drain_seconds`
  at 3600s. The 380s tail is a deliberate wait, not cleanup.

  Re-measured as decision → next decision, windowed per
  `(project, server, placement)` (the only correct partition — co-located
  placements swap concurrently, and a project-wide window makes one
  placement's reap absorb another's):

      swap_start_new          13s /  62s  (n=4419)
      swap_rollback           20s /  90s  (n=30)
      swap_reap_old            5s /  34s  (n=292)   <- the real figure
      swap_health_check_new    4s /  37s  (n=785)
      swap_wait_haproxy        4s / 101s  (n=229)
      swap_drain               0s /  17s  (n=2229)
      swap_wait_idle           0s /  52s  (n=2035)

  Reap is ~5s of critical path, not ~14s, and its tail is 34s, not 380s.
  B-445 §D10 moved it off the tick anyway (`OpsCenter.Jobs.SwapReapWorker`),
  but for the robustness reason rather than the wall-time one: it was a
  30s-timeout RPC holding an advisory lock and a pooled connection inside
  `invoke_actuator/2`'s transaction, and 14 of those 292 dispatches failed.

  Every safety gate we spent months arguing about is free at p50. All the
  time is in `swap_start_new`, and host traces show the parts we *can* see
  are not the cause — on a compute host a golden zvol create+dd+snapshot+clone is
  4-17s and Firecracker signals ready ~1s after boot. The remaining ~140s
  is `start_app` over SSH (migrations, daemon spawn, BEAM boot) plus tick
  latency, and it was **entirely uninstrumented**: fusebox emitted exactly
  one whole-call `[:fusebox, :vm, :start]` event, so the phase was a single
  opaque span. You cannot tune what you cannot see.

  ## The sink was silently missing (found while building this)

  `[:fusebox, :vm, :start]` has been forwarded to ops_center since B-005 and
  routed by `TelemetryHandler` to `SliWindow.record(:fusebox_vm_lifecycle, …)`
  — but `:fusebox_vm_lifecycle` is not in `SliWindow`'s `@tables`, so its ETS
  table is never created, and `increment/4` no-ops when the table is absent.
  Every one of those events has been dropped on the floor. Verified live:
  `SliWindow.slis()` returns only
  `[:health_check, :resource_metrics, :reconciler, :database_replication,
  :public_availability]`.

  That is the same "a failure whose signal is identical to success" class as
  B-772 / B-775. This table is a **persisted** sink precisely so the absence
  of data is visible as an empty table rather than as nothing at all.

  ## Shape

  One row per (VM start attempt, step). `step: :total` is the whole-call
  span, so `sum(steps) ≈ total` is a self-check on the instrumentation — if
  they diverge, time is being spent somewhere we still are not naming.

  Deliberately **denormalised to names, not FKs**: the telemetry payload
  carries `project_slug` / `server_name`, and resolving them to IDs would
  mean an unknown slug silently drops the row. An instrumentation table must
  not lose data to a join.

  Append-only, written by `TelemetryHandler` (single writer, manifest §4
  invariant 1), pruned at 14 days by `OpsCenter.Jobs.PruneReconcilerDecisions`
  on the same retention rationale as `reconciler_decisions` (manifest §4
  invariant 6 — bounded, not eternal).
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "vm_start_steps"
    repo OpsCenter.Repo

    custom_indexes do
      # Retention prune + fleet-wide time-window percentiles.
      index [:occurred_at]
      # "where does example_app's start_new time go this week" — the query this
      # table exists to answer.
      index [:project_slug, :occurred_at]
    end
  end

  code_interface do
    define :list, action: :read
    define :record
    define :since, args: [:start_time]
  end

  actions do
    defaults [:read, :destroy]

    create :record do
      accept [
        :project_slug,
        :server_name,
        :vm_name,
        :placement_name,
        :artifact_hash,
        :step,
        :duration_ms,
        :outcome,
        :reason,
        :occurred_at
      ]
    end

    read :since do
      argument :start_time, :utc_datetime_usec, allow_nil?: false
      filter expr(occurred_at >= ^arg(:start_time))
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
    end

    policy action_type([:create, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :project_slug, :string do
      allow_nil? false
      public? true
    end

    attribute :server_name, :string do
      public? true
      description "Which host ran the step. Nil only if fusebox could not name itself."
    end

    attribute :vm_name, :string do
      public? true
      description "The content-addressed VM name, e.g. example-app-03d170b87ca3."
    end

    attribute :placement_name, :string do
      default "default"
      public? true
    end

    attribute :artifact_hash, :string do
      public? true
    end

    attribute :step, :atom do
      allow_nil? false
      public? true

      constraints one_of: [
                    # Pre-flight: is the tarball/image on this host's disk?
                    # Non-zero here means distribution, not boot.
                    :ensure_artifact,
                    # Blue-green makes this a no-op; a recreate-swap project
                    # (build_agent, B-057 single-writer cache zvol) pays it.
                    :stop_others,
                    :write_env,
                    # Golden zvol create + dd + snapshot + clone. Host traces
                    # put this at 4-17s; this proves or refutes that at p90.
                    :inject_image,
                    # Firecracker boot to readiness signal (~1s observed).
                    :start_vm,
                    # SSH + migrations + daemon spawn + BEAM boot. §A measured
                    # this at p50 121.7s — ~85% of swap_start_new — and found it
                    # BIMODAL (~39s or ~122s, tracking neither project nor host).
                    # The `app_*` steps below are its §C9 decomposition.
                    :start_app,
                    # §C9: inside start_app, from Fusebox.VM.restart_app's shell
                    # markers. These sum to `start_app`; a run with no
                    # `bin/migrate` simply omits the two migrate spans.
                    # inc2: the HOST-SIDE round-trips. inc1's sum-of-parts check
                    # failed in prod (in-script phases summed to a near-constant
                    # ~37-44s across BOTH the 39s and 122s bands, while start_app
                    # ranged 40->144s), proving the variance lives out here — four
                    # separate SSH/SCP connections to a just-booted VM.
                    :app_push_env,
                    :app_push_token,
                    :app_push_endpoint,
                    :app_ssh_exec,
                    :app_ship_log,
                    # inc1: inside the restart shell.
                    :app_stop_sweep,
                    :app_migrate,
                    :app_migrate_settle,
                    :app_daemon_spawn,
                    :app_beam_appear,
                    :app_stability,
                    # The whole call, for sum-of-parts reconciliation.
                    :total
                  ]
    end

    attribute :duration_ms, :integer do
      allow_nil? false
      public? true
    end

    attribute :outcome, :atom do
      allow_nil? false
      default :ok
      public? true
      constraints one_of: [:ok, :error, :skipped]
    end

    attribute :reason, :string do
      public? true
      description "Error term, inspected + truncated. Nil on success."
    end

    attribute :occurred_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "Emitting host's clock when the step finished."
    end

    timestamps()
  end
end

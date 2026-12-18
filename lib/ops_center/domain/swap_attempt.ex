defmodule OpsCenter.Domain.SwapAttempt do
  @moduledoc """
  Append-only log of in-flight and historical phased VM swaps.

  Replaces the six swap-related columns that used to live on
  `ReplicaState` (`swap_phase`, `swap_target_version`,
  `swap_old_version`, `last_swap_error`, `last_swap_phase_at`,
  `last_apply_attempted_at`). Manifest §5.1 #12 + Incident 2026-05-03.

  ## Why a separate resource

  Heartbeat facts and swap control state have different writers,
  lifetimes, and correctness requirements. Commingling them on
  `ReplicaState` produced the 2026-05-03 cascade — stale
  `swap_target_version` survived a half-converged path and locked
  the next swap onto the wrong target. The structural fix is to make
  swap state *its own row* with these properties:

    * **One in-flight row per (project, server)** — enforced by a
      partial unique index where `ended_at IS NULL`. Two concurrent
      swaps for the same replica are structurally impossible.
    * **Set-once target fields** — `target_version`,
      `target_config_hash`, `previous_version` are written at row
      creation and never mutated. The Reconciler.Loop's old
      `next_phase_target/2` split (§5.1 #10) goes away: a fresh
      swap means a fresh row; an in-flight swap reads its own row.
    * **Append-only history** — every swap leaves a row in the table.
      `outcome` tells you how it ended (`:converged`, `:rolled_back`,
      or `:abandoned`). The drift dashboard and the manifest's audit
      contract (§4 invariant 6) read directly from this log.

  ## Lifecycle

      :swap_start_new (created)
            │
            ▼
      :swap_health_check_new
            │
            ├── ok ──► :swap_wait_haproxy ──► :swap_drain ──► :swap_reap_old ──► [ended :converged]
            │
            └── fail ──► :swap_rollback ──► [ended :rolled_back]

      Or, if a fresher intent arrives mid-flight:
      any phase ──► [ended :abandoned] + new row created at :swap_start_new
      (B-013 — intent-first precedence — wires the abandonment path)

  ## Writers

  Single writer for every column: `OpsCenter.ControlPlane.Reconciler.SwapBook`
  (via the actions defined here). SwapBook is the shared bookkeeping
  module invoked by BOTH dispatch paths — `Reconciler.Loop` and
  `ReconcilerShadowRun`'s B-014 authoritative dispatch (B-104: the
  writer is the bookkeeping module, not the call site). Heartbeats and
  observed-state writers do NOT touch this resource. Manifest §4
  invariant 1, playbook R9.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Domain.SwapAttempt

  postgres do
    table "swap_attempts"
    repo OpsCenter.Repo

    references do
      reference :project, on_delete: :delete
      reference :server, on_delete: :delete
    end

    # The :one_open_per_replica identity is a partial unique index —
    # ash_postgres needs the where clause in SQL form to generate the
    # migration.
    identity_wheres_to_sql one_open_per_replica: "ended_at IS NULL"
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]

    define :start,
      args: [
        :project_id,
        :server_id,
        :placement_name,
        :target_version,
        :target_config_hash,
        :previous_version
      ]

    define :advance_phase, args: [:phase]
    define :record_error, args: [:error]
    define :end_attempt, args: [:outcome]
    define :open_for_replica, args: [:project_id, :server_id, :placement_name]
    define :history_for_replica, args: [:project_id, :server_id, :placement_name]
  end

  actions do
    defaults [:read]

    read :open_for_replica do
      argument :project_id, :uuid, allow_nil?: false
      argument :server_id, :uuid, allow_nil?: false
      argument :placement_name, :string, allow_nil?: false
      get? true

      filter expr(
               project_id == ^arg(:project_id) and server_id == ^arg(:server_id) and
                 placement_name == ^arg(:placement_name) and is_nil(ended_at)
             )
    end

    read :history_for_replica do
      argument :project_id, :uuid, allow_nil?: false
      argument :server_id, :uuid, allow_nil?: false
      argument :placement_name, :string, allow_nil?: false

      filter expr(
               project_id == ^arg(:project_id) and server_id == ^arg(:server_id) and
                 placement_name == ^arg(:placement_name)
             )

      prepare build(sort: [started_at: :desc], limit: 25)
    end

    create :start do
      description """
      Open a new swap attempt. Writes target_version, target_config_hash,
      previous_version, phase=:swap_start_new, started_at=now,
      last_phase_at=now. The partial unique index refuses if another
      attempt is open for this (project, server) — caller must abandon
      the open one first (B-013 surfaces this explicitly).
      """

      accept [
        :project_id,
        :server_id,
        :placement_name,
        :target_version,
        :target_config_hash,
        :previous_version
      ]

      change set_attribute(:phase, :swap_start_new)
      change set_attribute(:started_at, &DateTime.utc_now/0)
      change set_attribute(:last_phase_at, &DateTime.utc_now/0)
    end

    update :advance_phase do
      description """
      Advance to the next phase. Updates `phase`, refreshes
      `last_phase_at` to now, and clears `error` (a successful
      transition implicitly resolves the prior failure).
      Refuses if the attempt is already ended (`ended_at` non-nil).
      """

      accept [:phase]
      require_atomic? false

      change fn changeset, _ctx ->
        case Ash.Changeset.get_attribute(changeset, :ended_at) do
          nil ->
            changeset
            |> SwapAttempt.accrue_phase_time()
            |> Ash.Changeset.force_change_attribute(:last_phase_at, DateTime.utc_now())
            |> Ash.Changeset.force_change_attribute(:error, nil)

          _ended_at ->
            Ash.Changeset.add_error(changeset, "cannot advance ended swap_attempt")
        end
      end
    end

    update :record_error do
      description """
      Record a phase failure on the open attempt. Does NOT change
      `phase` — the reconciler decides on the next tick whether to
      stay in the failing phase (retry within budget) or roll back.
      """

      accept [:error]
      require_atomic? false
    end

    update :end_attempt do
      description """
      Stamp `ended_at` and `outcome`. Once ended, the row is immutable
      via the actions defined here.
      """

      argument :outcome, :atom do
        allow_nil? false
        constraints one_of: [:converged, :rolled_back, :abandoned]
      end

      require_atomic? false

      change fn changeset, _ctx ->
        outcome = Ash.Changeset.get_argument(changeset, :outcome)

        changeset
        |> SwapAttempt.accrue_phase_time()
        |> Ash.Changeset.force_change_attribute(:outcome, outcome)
        |> Ash.Changeset.force_change_attribute(:ended_at, DateTime.utc_now())
      end
    end
  end

  policies do
    policy always() do
      authorize_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :placement_name, :string do
      description """
      The placement label of the VM slot this swap belongs to (B-410), part of
      the open-attempt key `(project, server, placement_name)` so two co-located
      same-slug VMs on one host each hold their own in-flight swap. Defaults to
      the sentinel "default" — byte-identical for single-placement projects.
      Single writer: Reconciler.SwapBook via :start (set once; never mutated).
      """

      allow_nil? false
      default "default"
      public? true
    end

    attribute :target_version, :string do
      description """
      Artifact hash this swap is converging towards.
      Set once at row creation; never mutated.
      Single writer: Reconciler.SwapBook (shared by Loop + ShadowRun, B-104) via :start action.
      """

      allow_nil? false
      public? true
    end

    attribute :target_config_hash, :string do
      description """
      Config hash this swap targets.
      Set once at row creation; never mutated.
      Single writer: Reconciler.SwapBook (shared by Loop + ShadowRun, B-104) via :start action.
      """

      public? true
    end

    attribute :previous_version, :string do
      description """
      The observed_version on the replica at the moment this swap
      was started — i.e. the artifact the old VM is running. Used by
      :swap_reap_old to identify the VM to stop. Immune to heartbeat
      clobbering because heartbeats don't write this resource.
      Set once at row creation; never mutated.
      Single writer: Reconciler.SwapBook (shared by Loop + ShadowRun, B-104) via :start action.
      """

      public? true
    end

    attribute :phase, :atom do
      constraints one_of: [
                    :swap_start_new,
                    :swap_health_check_new,
                    :swap_wait_haproxy,
                    :swap_drain,
                    :swap_reap_old,
                    :swap_rollback
                  ]

      description """
      Current phase of the phased VM swap pipeline. See manifest §3.4.1.
      Single writer: Reconciler.SwapBook (shared by Loop + ShadowRun, B-104) via :advance_phase action.
      """

      allow_nil? false
      default :swap_start_new
      public? true
    end

    attribute :last_phase_at, :utc_datetime_usec do
      description """
      When `phase` last changed. Used by timer-driven phases
      (`:swap_wait_haproxy`, `:swap_drain`) to advance after a
      fixed cool-down, and by `:swap_health_check_new` to enforce
      the per-project `health_check_grace_seconds` budget.
      Single writer: Reconciler.SwapBook (shared by Loop + ShadowRun, B-104) via :advance_phase action.
      """

      allow_nil? false
      default &DateTime.utc_now/0
      public? true
    end

    attribute :phase_timings, :map do
      description """
      Seconds spent in each phase, accumulated as the attempt advances
      (B-899): `%{"swap_start_new" => 412.3, "swap_health_check_new" => 61.0}`.

      Exists because nothing recorded where a swap's time went. `last_phase_at`
      holds only the CURRENT phase's start, so once a swap moves on, how long
      the previous phase took is gone. Deriving it from `reconciler_decisions`
      does not work either — those timestamps are the reconciler's polling
      cadence, not work duration. a compute host swaps measurably ~3x slower than
      a compute host for identical artifacts and four rounds of inference failed to
      localise it; this makes the question answerable with one query.

      Summed rather than overwritten, because a phase can be re-entered (a
      `:swap_health_check_new` retry inside the grace budget re-fires every
      tick). Total across the map should approximate `ended_at - started_at`.
      """

      default %{}
      public? true
    end

    attribute :error, :string do
      description """
      Last error from any phase that failed. Surfaced on /drift so
      the operator can see which step is stuck. Cleared on the next
      successful phase advance (a recovery is implicit when the swap
      makes progress).
      Single writer: Reconciler.SwapBook (shared by Loop + ShadowRun, B-104) via :record_error action;
      cleared as a side effect of :advance_phase.
      """

      public? true
    end

    attribute :started_at, :utc_datetime_usec do
      description "When this attempt was opened. Set once at :start; never mutated."
      allow_nil? false
      default &DateTime.utc_now/0
      public? true
    end

    attribute :ended_at, :utc_datetime_usec do
      description """
      When this attempt terminated. Nil while in flight.
      Set once via :end_attempt; never mutated.
      """

      public? true
    end

    attribute :outcome, :atom do
      constraints one_of: [:converged, :rolled_back, :abandoned]

      description """
      How this attempt ended. Nil while in flight.
        * `:converged` — VM swap completed successfully.
        * `:rolled_back` — health check failed; new VM reaped; old VM
          still serving.
        * `:abandoned` — a fresher intent arrived; this attempt was
          aborted in favour of a new one targeting the new
          `desired_version`. See B-013.
      Single writer: Reconciler.SwapBook (shared by Loop + ShadowRun, B-104) via :end_attempt action.
      """

      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      public? true
    end

    belongs_to :server, OpsCenter.Domain.Server do
      allow_nil? false
      public? true
    end
  end

  identities do
    # Partial unique: at most one in-flight (ended_at IS NULL) attempt per
    # PLACEMENT (B-410: keyed by placement_name so a co-located pair — web +
    # ingest on one host — can each have one open swap). The reconciler's
    # :swap_start_new logic relies on this — a second :start raises and the
    # caller knows to abandon the open one first. Byte-identical for
    # single-placement projects (all rows carry "default").
    identity :one_open_per_replica, [:project_id, :server_id, :placement_name] do
      where expr(is_nil(ended_at))
    end
  end

  @doc """
  Add the time spent in the phase this changeset is leaving to `phase_timings`.

  Called from `:advance_phase` and `:end_attempt` BEFORE `last_phase_at` is
  refreshed — it reads the value still on the record, so ordering matters.

  Best-effort by construction: a row with no `last_phase_at` or no `phase`
  (neither should happen; both are `allow_nil? false`) leaves the map untouched
  rather than failing the transition. Bookkeeping must never be the reason a
  swap cannot advance.
  """
  @spec accrue_phase_time(Ash.Changeset.t()) :: Ash.Changeset.t()
  def accrue_phase_time(changeset) do
    with %DateTime{} = since <- Ash.Changeset.get_data(changeset, :last_phase_at),
         phase when not is_nil(phase) <- Ash.Changeset.get_data(changeset, :phase) do
      key = to_string(phase)
      elapsed = DateTime.diff(DateTime.utc_now(), since, :millisecond) / 1000

      timings =
        changeset
        |> Ash.Changeset.get_data(:phase_timings)
        |> Kernel.||(%{})
        |> Map.update(key, elapsed, &(&1 + elapsed))
        |> Map.new(fn {k, v} -> {k, Float.round(v / 1, 1)} end)

      Ash.Changeset.force_change_attribute(changeset, :phase_timings, timings)
    else
      _ -> changeset
    end
  end
end

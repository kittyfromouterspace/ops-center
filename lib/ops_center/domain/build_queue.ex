defmodule OpsCenter.Domain.BuildQueue do
  @moduledoc """
  Serialization buffer for build attempts.

  The webhook enqueues a row per push; an Oban worker drains them one
  at a time per project so concurrent pushes can't pile up on the
  build server.

  Not the source of truth for "what should run" — that's
  `ProjectIntent`. This is a queue + audit log of build attempts.

  See `docs/future-architecture.md` §4.4.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.PubSub.Broadcaster

  postgres do
    table "build_queue"
    repo OpsCenter.Repo

    # B-784: the SQL form of `unique_pending`'s `where`, so the generated unique
    # index is PARTIAL. This must stay in step with the identity's expression —
    # AshPostgres cannot derive it, and a mismatch would put the DB constraint
    # and the application's idempotency rule out of agreement.
    identity_wheres_to_sql unique_pending: "status IN ('queued', 'building')"
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :enqueue
    define :next_queued, args: [:project_id]
    define :next_queued_globally
    define :recent_for_project, args: [:project_id]
    # claim / mark_done / mark_failed / cancel are called via
    # Ash.Changeset.for_update directly with the record in hand.
  end

  actions do
    defaults [:read, :destroy]

    create :enqueue do
      description "Idempotent on (project_id, source_ref) while in :queued/:building."
      accept [:project_id, :source_ref, :source_branch, :verify_tag]

      change set_attribute(:status, :queued)

      upsert? true
      upsert_identity :unique_pending
      # On upsert (same project+sha pushed again before the build starts),
      # we deliberately do nothing — the existing queued row is fine.
      upsert_fields []
    end

    update :claim do
      require_atomic? false
      argument :worker_node, :string, allow_nil?: false

      change fn changeset, _ctx ->
        worker = Ash.Changeset.get_argument(changeset, :worker_node)

        changeset
        |> Ash.Changeset.change_attribute(:status, :building)
        |> Ash.Changeset.change_attribute(:claimed_by, worker)
        |> Ash.Changeset.change_attribute(:claimed_at, DateTime.utc_now())
      end

      change after_action(fn _, row, _ ->
               Broadcaster.broadcast(:build_queue, %{
                 status: :building,
                 project_id: row.project_id
               })

               {:ok, row}
             end)
    end

    update :mark_done do
      require_atomic? false
      argument :artifact_hash, :string, allow_nil?: false

      change fn changeset, _ctx ->
        hash = Ash.Changeset.get_argument(changeset, :artifact_hash)

        changeset
        |> Ash.Changeset.change_attribute(:status, :done)
        |> Ash.Changeset.change_attribute(:artifact_hash, hash)
        |> Ash.Changeset.change_attribute(:finished_at, DateTime.utc_now())
      end

      change after_action(fn _, row, _ ->
               Broadcaster.broadcast(:build_queue, %{status: :done, project_id: row.project_id})
               {:ok, row}
             end)
    end

    update :mark_failed do
      require_atomic? false
      argument :error_message, :string, allow_nil?: false

      change fn changeset, _ctx ->
        msg = Ash.Changeset.get_argument(changeset, :error_message)

        changeset
        |> Ash.Changeset.change_attribute(:status, :failed)
        |> Ash.Changeset.change_attribute(:error_message, msg)
        |> Ash.Changeset.change_attribute(:finished_at, DateTime.utc_now())
      end

      change after_action(fn _, row, _ ->
               Broadcaster.broadcast(:build_queue, %{status: :failed, project_id: row.project_id})
               {:ok, row}
             end)
    end

    update :cancel do
      require_atomic? false

      change fn changeset, _ctx ->
        changeset
        |> Ash.Changeset.change_attribute(:status, :cancelled)
        |> Ash.Changeset.change_attribute(:finished_at, DateTime.utc_now())
      end
    end

    # B-067: live build monitoring actions
    update :record_step do
      require_atomic? false
      accept [:current_step, :step_started_at, :steps_completed]

      change after_action(fn _, row, _ ->
               Broadcaster.broadcast(:build_queue, %{
                 build_queue_id: row.id,
                 project_id: row.project_id,
                 event: :step,
                 status: row.status,
                 current_step: row.current_step
               })

               {:ok, row}
             end)
    end

    update :append_log do
      require_atomic? false
      accept [:log_tail]

      change after_action(fn _, row, _ ->
               Broadcaster.broadcast(:build_queue, %{
                 build_queue_id: row.id,
                 project_id: row.project_id,
                 event: :log
               })

               {:ok, row}
             end)
    end

    read :next_queued do
      description "Oldest :queued row for a project. nil if none."
      argument :project_id, :uuid, allow_nil?: false
      get? true
      filter expr(project_id == ^arg(:project_id) and status == :queued)
      prepare build(sort: [inserted_at: :asc], limit: 1)
    end

    read :next_queued_globally do
      description "Oldest :queued row across all projects. nil if none."
      get? true
      filter expr(status == :queued)
      prepare build(sort: [inserted_at: :asc], limit: 1)
    end

    read :recent_for_project do
      argument :project_id, :uuid, allow_nil?: false
      filter expr(project_id == ^arg(:project_id))
      prepare build(sort: [inserted_at: :desc], limit: 50)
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
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action([
             :enqueue,
             :claim,
             :mark_done,
             :mark_failed,
             :cancel,
             :record_step,
             :append_log
           ]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :source_ref, :string do
      description "Git SHA to build."
      allow_nil? false
      public? true
    end

    attribute :verify_tag, :string do
      public? true

      description """
      B-4874: build only if this tag is signed by a key in the release
      channel's allowed signers and names `source_ref`. The claim payload
      carries the tag and the signers; the builder refuses otherwise.
      """
    end

    attribute :source_branch, :string do
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:queued, :building, :done, :failed, :cancelled]
      default :queued
      allow_nil? false
      public? true
    end

    attribute :claimed_by, :string do
      description "Build worker node name that claimed this build."
      public? true
    end

    attribute :claimed_at, :utc_datetime_usec do
      public? true
    end

    attribute :finished_at, :utc_datetime_usec do
      public? true
    end

    attribute :artifact_hash, :string do
      description "Populated when the build completes successfully."
      public? true
    end

    attribute :error_message, :string do
      public? true
    end

    # B-067: live build monitoring fields
    attribute :current_step, :string do
      description "Step currently executing, e.g. 'compile'."
      public? true
    end

    attribute :step_started_at, :utc_datetime_usec do
      description "When current_step began (for elapsed display)."
      public? true
    end

    attribute :steps_completed, {:array, :map} do
      description "[{name, status, duration_ms, finished_at}, ...]"
      public? true
      default []
    end

    attribute :log_tail, {:array, :string} do
      description "Ring buffer of last 200 log lines from the build agent."
      public? true
      default []
    end

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      public? true
    end
  end

  identities do
    # Only one PENDING row per (project, source_ref) — re-enqueueing the same
    # SHA before the build starts is a no-op upsert.
    #
    # B-784: the `where` is load-bearing and was missing. Without it the
    # identity matched TERMINAL rows too, so a `failed` row absorbed every
    # re-enqueue of that SHA (`upsert_fields []` changed nothing) while Ash
    # returned {:ok, row} and `BuildIntake` reported `:ok`. Consequence: once a
    # build failed — or was reaped by StaleBuildReaper, whose whole job is to
    # fail a stuck row so the queue can move — that commit could NEVER be
    # rebuilt. The reaper unblocked the queue and then its own `failed` row
    # blocked the retry; GitHubHeadPoller logged "ENQUEUED missed build" every
    # 5 minutes having enqueued nothing. Observed 2026-07-29: a merged, green
    # ops_center change sat undeployable for ~2 h with no error anywhere.
    identity :unique_pending, [:project_id, :source_ref] do
      where expr(status in [:queued, :building])
    end
  end
end

defmodule OpsCenter.Domain.ProjectIntent do
  @moduledoc """
  Declared desired state for a project.

  One row per project. The reconciliation loop reads this together with the
  matching `ReplicaState` rows and drives reality toward the values declared
  here. See `docs/future-architecture.md`.

  Mutated by:
    * GitHub webhook (sets `desired_version` once a build artifact exists)
    * Secret/env changes (recomputes `desired_config_hash`)
    * Operator UI (`paused`, manual rollback)

  Never mutated by the reconciler — the reconciler only reads.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Access.Checks.FleetOperator
  alias OpsCenter.ControlPlane.Changes.BroadcastIntentChange
  alias OpsCenter.ControlPlane.Changes.SyncCronFileOnVersion

  require Ash.Query

  postgres do
    table "project_intents"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :for_project, args: [:project_id]
    define :create
    define :update
    define :destroy
    define :upsert_for_project
    define :pause, args: [:project_id]
    define :resume, args: [:project_id]
    define :request_migrations
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :project_id,
        :desired_version,
        :desired_source_ref,
        :desired_config_hash,
        :replica_servers,
        :source_ref,
        :source_branch,
        :paused,
        :version_pinned,
        :health_check_grace_seconds,
        :deploy_coalesce_seconds
      ]

      change BroadcastIntentChange
      change SyncCronFileOnVersion
    end

    update :update do
      require_atomic? false

      accept [
        :desired_version,
        :desired_source_ref,
        :desired_config_hash,
        :replica_servers,
        :source_ref,
        :source_branch,
        :paused,
        :version_pinned,
        :health_check_grace_seconds,
        :deploy_coalesce_seconds,
        :desired_version_set_at
      ]

      validate __MODULE__.Validations.ControlPlaneAdoption

      change BroadcastIntentChange
      change SyncCronFileOnVersion
    end

    create :upsert_for_project do
      accept [
        :project_id,
        :desired_version,
        :desired_source_ref,
        :desired_config_hash,
        :replica_servers,
        :source_ref,
        :source_branch,
        :paused,
        :health_check_grace_seconds
      ]

      upsert? true
      upsert_identity :unique_per_project

      # NOTE: :paused is deliberately NOT in upsert_fields. This action is the
      # webhook's create-or-update on every push, and its attrs never carry
      # :paused — so listing it here wrote the create-default (false) over an
      # operator's `paused: true` on every push, silently un-pausing the project
      # (manifest invariant 7: operator override must hold). Pause/resume is
      # owned solely by the :pause / :resume actions. Same reasoning keeps
      # :paused out of the picture on the upsert path.
      #
      # :health_check_grace_seconds is out for the same reason (2026-06-08): the
      # webhook attrs never carry it, so listing it here clobbered an operator's
      # override (e.g. build_agent's 180s grace, needed because its ~85-90s boot
      # was reaped at the 90s default) back to nil on every push → the flap
      # returned. The attribute is operator-only via the :update action; the
      # upsert (webhook) must leave it untouched.
      #
      # :version_pinned is out for the identical reason (B-192): it's an
      # operator-only flag; the upsert (webhook) must never write it.
      upsert_fields [
        :desired_version,
        :desired_source_ref,
        :desired_config_hash,
        :replica_servers,
        :source_ref,
        :source_branch
      ]

      change BroadcastIntentChange
      change SyncCronFileOnVersion
    end

    read :for_project do
      argument :project_id, :uuid, allow_nil?: false
      get? true
      filter expr(project_id == ^arg(:project_id))
    end

    # B-5264: the next VM start of this project runs bin/migrate whatever its
    # peers prove (a refresh replaced the database under an unchanged
    # version). The actuator consumes it (:clear_migration_request).
    update :request_migrations do
      accept []
      change set_attribute(:migrate_requested_at, &DateTime.utc_now/0)
    end

    update :clear_migration_request do
      accept []
      change set_attribute(:migrate_requested_at, nil)
    end

    action :pause, :string do
      argument :project_id, :uuid, allow_nil?: false

      run fn input, _context ->
        set_paused(input.arguments.project_id, true, "paused")
      end
    end

    action :resume, :string do
      argument :project_id, :uuid, allow_nil?: false

      run fn input, _context ->
        set_paused(input.arguments.project_id, false, "resumed")
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if FleetOperator
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    # B-4847: fleet operators (admin; :user only with USER_ROLE_SCOPE=fleet)
    # steer the reconciler. The mission UI now calls these as the signed-in
    # user instead of authorize?: false.
    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if FleetOperator
    end

    policy action([:pause, :resume, :upsert_for_project]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if FleetOperator
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :desired_version, :string do
      description """
      sha256 hex of the artifact that should be running.
      Single writer: OpsCenter.Domain.Changes.PromoteIntentOnReadyArtifact
      (after_action on BuildArtifact :ready). Operator overrides go through
      the same write path via the :update action (manifest §2.5 operator lever).
      """

      public? true
    end

    attribute :desired_source_ref, :string do
      description """
      Git SHA of the most recent push for this branch. Set immediately by
      the webhook; build pipeline promotes the matching artifact's hash into
      desired_version.
      Single writer: OpsCenterWeb.Api.GithubWebhookController on every
      push event (manifest §2.1, §4 invariant 1).
      """

      public? true
    end

    attribute :desired_config_hash, :string do
      description """
      sha256 hex of canonical env+secrets snapshot. Nil until first computation.
      Single writer: OpsCenter.ControlPlane.SyncIntent.recompute (after_action
      on Project / Secret / ContainerBinding mutations).
      Note: today this hashes input rows; B-016 changes it to hash the
      EnvBuilder output bytes so EnvBuilder code changes also bump the hash.
      """

      public? true
    end

    attribute :replica_servers, {:array, :string} do
      description ~s(Server names that should each run one replica, e.g. ["server4", "server5"]. Writer: operator only via update action.)
      default []
      public? true
    end

    attribute :source_ref, :string do
      description "Git SHA that produced desired_version. Co-written with desired_version by PromoteIntentOnReadyArtifact."
      public? true
    end

    attribute :source_branch, :string do
      description "Branch the most recent webhook fired for. Single writer: GithubWebhookController."
      public? true
    end

    attribute :migrate_requested_at, :utc_datetime_usec do
      description """
      B-5264: a one-shot request that the next VM start runs bin/migrate even
      when a healthy peer already proved this version's migrations (an
      anonymised refresh replaced test's data under the same version). Set by
      the refresh, consumed by the actuator.
      """

      allow_nil? true
      public? true
    end

    attribute :paused, :boolean do
      description """
      When true, reconciler does not act for this project.
      Operator escape hatch (manifest §5.3 amendment). Writer: operator only
      via update action.
      """

      default false
      allow_nil? false
      public? true
    end

    attribute :health_check_grace_seconds, :integer do
      description """
      Per-project budget for :swap_health_check_new to keep retrying before
      transitioning to :swap_rollback. Heavyweight apps (e.g. ones with long
      synchronous boot work) need a larger window than the 10s single-attempt
      timeout. Nil = use reconciler default. See manifest §3.4 / §5.1 #1
      retry-budget.
      Writer: operator only via update action.
      """

      public? true
    end

    attribute :version_pinned, :boolean do
      description """
      B-192: when true, `desired_version` is NOT auto-promoted from a freshly
      built artifact (PromoteIntentOnReadyArtifact skips this project). The
      operator advances `desired_version` deliberately via the :update action.
      Lets a project (e.g. example_app_ingest) ride another project's artifacts on
      its own cadence — a long ingest run isn't killed by an unrelated push.
      Writer: operator only via update action. Like :paused, deliberately kept
      out of upsert_fields so the webhook can never clobber it.
      """

      default false
      allow_nil? false
      public? true
    end

    attribute :deploy_coalesce_seconds, :integer do
      description """
      B-229 #4: per-project quiet-window (seconds) the reconciler uses to
      coalesce a burst of rapid pushes into fewer swaps — each swap is a 503-risk
      window. Leading-edge (2026-07-11): the FIRST swap of a burst fires
      immediately (a replica quiet for ≥ this window); only mid-burst swaps (a
      swap dispatched < this window ago) are held in `:await_deploy_settle`. So an
      isolated deploy is NOT delayed; the grace period after the first deploy
      comes from `max_swap_interval_seconds` (B-428). A newer push within the
      window resets the clock (the promote path restamps `desired_version_set_at`).
      Nil = use the reconciler default; 0 disables coalescing for this project.
      Only gates a routine version-drift swap — self-healing of a crashed/down VM
      is never delayed. Writer: operator only via the :update action (kept out of
      the webhook upsert like :health_check_grace_seconds, so a push can't clobber it).
      """

      public? true
    end

    attribute :desired_version_set_at, :utc_datetime_usec do
      description """
      B-229 #4: when `desired_version` last changed. Stamped by the
      promote_intent_on_ready_artifact trigger (and PromoteIntentOnReadyArtifact)
      on every promotion; read by the reconciler's deploy-coalesce window. Single
      writer: the promotion path. Nil on legacy rows = treated as "set long ago"
      (no coalesce delay).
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
  end

  identities do
    identity :unique_per_project, [:project_id]
  end

  defp set_paused(project_id, value, label) do
    query = Ash.Query.filter(__MODULE__, project_id == ^project_id)

    case Ash.read_one(query, authorize?: false) do
      {:ok, nil} ->
        {:error, "no intent row for project #{project_id}"}

      {:ok, intent} ->
        with {:ok, _} <-
               intent
               |> Ash.Changeset.for_update(:update, %{paused: value})
               |> Ash.update(authorize?: false) do
          {:ok, "intent for project #{project_id} #{label}"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end

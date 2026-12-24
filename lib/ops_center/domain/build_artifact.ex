defmodule OpsCenter.Domain.BuildArtifact do
  @moduledoc """
  An immutable, content-addressed build artifact.

  One row per (project, sha256). The artifact file lives at
  `/var/lib/firecracker/artifacts/<project>/<artifact_hash>.ext4` on each
  server listed in `present_on_servers`.

  Replaces the old timestamped tarball + mutable `-current.ext4` symlink
  scheme. See `docs/future-architecture.md`.

  Mutated by:
    * Build worker (creates row on claim; updates `status`; sets file metadata)
    * Distribution worker (appends to `present_on_servers` after copy)
    * Garbage collector (sets `:gc_eligible`, then destroys row + file)

  Never overwritten — content-addressed means the hash IS the identity.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.ControlPlane.Changes.MirrorArtifactToDependents
  alias OpsCenter.ControlPlane.Changes.PromoteIntentOnReadyArtifact

  postgres do
    table "build_artifacts"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :for_hash, args: [:project_id, :artifact_hash]
    define :create
    define :update
    define :destroy
    define :mark_present_on
    define :mark_status
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :project_id,
        :artifact_hash,
        :artifact_kind,
        :source_ref,
        :source_branch,
        :source_ref_from,
        :commit_count,
        :changed_paths,
        :tickets,
        :release_tag,
        :release_tag_signer,
        :size_bytes,
        :present_on_servers,
        :status,
        :build_started_at,
        :build_finished_at,
        :build_log_excerpt,
        :cron_file,
        :anonymise_rules
      ]

      change PromoteIntentOnReadyArtifact
      change MirrorArtifactToDependents
    end

    # B-4874: a verified build of a hash that already exists (same commit
    # built before, e.g. an rc and the final tag on one commit) records its tag.
    update :record_release_tag do
      accept [:release_tag, :release_tag_signer]
    end

    # B-43: a re-registration of an existing hash records the build's cron
    # file (nil = the commit has none).
    update :record_cron_file do
      accept [:cron_file]
    end

    update :update do
      accept [
        :size_bytes,
        :present_on_servers,
        :status,
        :build_started_at,
        :build_finished_at,
        :build_log_excerpt
      ]
    end

    read :for_hash do
      argument :project_id, :uuid, allow_nil?: false
      argument :artifact_hash, :string, allow_nil?: false
      get? true
      filter expr(project_id == ^arg(:project_id) and artifact_hash == ^arg(:artifact_hash))
    end

    update :mark_present_on do
      require_atomic? false
      argument :server_name, :string, allow_nil?: false

      change fn changeset, _context ->
        existing = Ash.Changeset.get_attribute(changeset, :present_on_servers) || []
        server = Ash.Changeset.get_argument(changeset, :server_name)

        if server in existing do
          changeset
        else
          Ash.Changeset.change_attribute(changeset, :present_on_servers, existing ++ [server])
        end
      end
    end

    update :mark_status do
      require_atomic? false
      argument :new_status, :atom, allow_nil?: false

      change fn changeset, _context ->
        new_status = Ash.Changeset.get_argument(changeset, :new_status)
        previous_status = Ash.Changeset.get_data(changeset, :status)

        changeset = Ash.Changeset.change_attribute(changeset, :status, new_status)

        # Stamp the GC grace clock exactly once, at the :gc_eligible
        # transition. Cleared if a row ever leaves :gc_eligible (doesn't
        # happen by design, but a stale stamp must not shortcut a future
        # grace window).
        cond do
          new_status == :gc_eligible and previous_status != :gc_eligible ->
            Ash.Changeset.change_attribute(changeset, :gc_eligible_at, DateTime.utc_now())

          new_status != :gc_eligible ->
            Ash.Changeset.change_attribute(changeset, :gc_eligible_at, nil)

          true ->
            changeset
        end
      end

      change PromoteIntentOnReadyArtifact
      change MirrorArtifactToDependents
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

    policy action([:mark_present_on, :mark_status]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :artifact_hash, :string do
      description """
      sha256 hex of the artifact contents.
      Immutable once written. Single writer: build_agent (via
      POST /api/internal/artifacts) on artifact creation.
      """

      allow_nil? false
      public? true
    end

    attribute :source_ref, :string do
      description """
      Git SHA the artifact was built from.
      Single writer: build_agent on artifact creation.
      """

      public? true
    end

    attribute :source_branch, :string do
      description "Branch the build was triggered from. Single writer: build_agent on artifact creation."
      public? true
    end

    attribute :source_ref_from, :string do
      description """
      Git SHA of the *previous* deployed artifact for this project — the
      exclusive lower bound of this artifact's commit range (B-738).
      `git log source_ref_from..source_ref` reproduces exactly the commits
      this artifact contains.

      Nil means the range is **unknown**, not empty: pull-mode builds, the
      bootstrap case (no prior ready artifact), and force-push/GC'd history
      all produce nil. Never read nil as "no commits changed".

      Single writer: build_agent on artifact creation.
      """

      public? true
    end

    attribute :commit_count, :integer do
      description """
      Number of commits in `source_ref_from..source_ref` (B-738) — this
      artifact's blast radius. 1 for the common single-push build; higher
      when pushes batched into one build. 0 is meaningful (a rebuild of the
      same SHA); nil means unknown (see `source_ref_from`).

      Single writer: build_agent on artifact creation.
      """

      public? true
    end

    attribute :changed_paths, {:array, :string} do
      description """
      Repo-relative paths changed across the whole commit range (B-738),
      capped — see `@changed_paths_cap` on the build_agent side. Nil when
      the range is unknown; an empty list means "genuinely nothing changed".

      Advisory only: used to explain a deploy, never to gate one.
      Single writer: build_agent on artifact creation.
      """

      public? true
    end

    attribute :release_tag, :string do
      public? true

      description """
      B-4874: the signed release tag this artifact was built from. Set by the
      builder only after `git verify-tag` accepted the tag against the
      installation's allowed signers and the tag named `source_ref`. Nil for
      every other build.
      """
    end

    attribute :release_tag_signer, :string do
      public? true
      description "B-4874: SHA256 fingerprint of the key that signed `release_tag`."
    end

    attribute :cron_file, :map do
      allow_nil? true
      public? true

      description """
      B-43: the app's `.opscenter/cron.yml`, validated and normalised by the
      builder (`%{"version" => 1, "jobs" => [...]}`; job keys as `set_cron`
      takes them). nil = the commit has no file. Synced into the project's
      file-managed crons when this artifact becomes the desired version.
      """
    end

    attribute :tickets, {:array, :string} do
      description """
      The `Ticket: B-NNN` git trailers of the commits in
      `source_ref_from..source_ref` (B-2021, fleet commit convention), unique
      and sorted. Nil means the range is unknown; an empty list means the
      range is known and no commit carried a ticket. `change_failure_rate`
      attributes failed deploys to tickets through it.

      Single writer: build_agent on artifact creation.
      """

      public? true
    end

    attribute :size_bytes, :integer do
      description "ext4 image size in bytes. Single writer: build_agent on artifact creation."
      public? true
    end

    attribute :present_on_servers, {:array, :string} do
      description """
      Server names where the artifact file is currently on disk.
      Writers (intentionally two-stage):
        - build_agent (POST /api/internal/artifacts/:hash/present_on) after
          a successful copy.
        - Fusebox future inventory sweep (manifest §5.1 #7 follow-up) —
          authoritative reconciliation against /var/lib/firecracker/artifacts/.
      Until #7 ships, build_agent is the single writer.
      """

      default []
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:pending, :building, :ready, :failed, :gc_eligible]
      default :pending
      allow_nil? false
      public? true

      description """
      Lifecycle status of the artifact.
      Writers:
        - build_agent transitions :pending → :building → :ready / :failed
          via POST /api/internal/artifacts/:hash/status.
        - OpsCenter.Jobs.ArtifactGc transitions :ready → :gc_eligible when
          the keep-window expires and no current intent references the hash.
      Transitions are append-only — once :ready, stays :ready unless GC.
      """
    end

    attribute :artifact_kind, :atom do
      constraints one_of: [:image, :tarball]
      default :image
      allow_nil? false
      public? true

      description """
      Whether the stored artifact is a bootable `.ext4` image (`:image` —
      legacy / bare-metal-style, the artifact IS the bootable image) or a
      release `.tar.gz` (`:tarball` — B-120) that Fusebox assembles into a
      bootable image on the target host from the local daily-prebaked base.
      Single writer: build_agent on artifact creation (legacy rows default
      `:image`). Drives the actuator's distribution `:extension` and Fusebox's
      assemble-vs-direct-boot choice.
      """
    end

    attribute :gc_eligible_at, :utc_datetime_usec do
      description """
      When status transitioned to :gc_eligible. Set once by the
      :mark_status action; nil while the artifact is live. ArtifactGc's
      delete phase gates its grace window on THIS column, not
      updated_at — the 2026-06-07 incident proved updated_at is
      clobbered by unrelated writers (the Fusebox inventory
      reconciliation touched every row every cycle, so the
      updated_at-based grace never expired and GC never deleted a
      single file; the stores grew to 381/615 GB).
      Single writer: OpsCenter.Jobs.ArtifactGc via :mark_status.
      """

      public? true
    end

    attribute :build_started_at, :utc_datetime_usec do
      description "Build kickoff timestamp. Single writer: build_agent."
      public? true
    end

    attribute :build_finished_at, :utc_datetime_usec do
      description "Build completion timestamp. Single writer: build_agent."
      public? true
    end

    # B-5263: the app's .opscenter/anonymise.yml at this build's commit, as
    # the builder read it (nil: the repo has none). Read when checking
    # coverage and at refresh time, so the rules match this build's schema.
    attribute :anonymise_rules, :string do
      allow_nil? true
      public? true
      constraints max_length: 262_144, trim?: false, allow_empty?: true
    end

    attribute :build_log_excerpt, :string do
      description "Tail of the build log; full logs live in VictoriaLogs. Single writer: build_agent."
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
    identity :unique_per_artifact, [:project_id, :artifact_hash]
  end
end

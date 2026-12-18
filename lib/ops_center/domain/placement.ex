defmodule OpsCenter.Domain.Placement do
  @moduledoc """
  A typed VM slot within a Project — one row per `(project, server_name, name)`.

  Today a Project is mono-role: its `role`/caps (via `config`), VM resources
  (`cpu_units` / `memory_mb` / `disk_size_mb` / `sidecar_path`) and version pin
  (`ProjectIntent.version_pinned` / `desired_version`) are all PROJECT-WIDE, so
  an app whose nodes differ on any of those (example_app: web vs ingest vs build
  vs parse) is forced into one Project per role. `Placement` is the per-VM
  layer that dissolves that (B-390/B-401): a single Project carries N placements,
  each role-tagged and sized independently.

  Note `(project, server)` is NOT unique — a compute host runs BOTH a web and an ingest
  VM — so the placement key includes `name` (the placement label, e.g. "web" /
  "ingest" / "build" / "parse").

  ## Fallback contract (consumed by B-402 EnvBuilder / B-395 actuator / B-396
  reconciler)

  Every override field is nullable and falls back to the owning Project /
  ProjectIntent when `nil`, so introducing this resource changes NO behaviour
  until the consumers switch to it, and a single-placement project never needs a
  row:

    * `role` / `caps` / `config`  → fall back to `Project.config`
    * `cpu_units` / `memory_mb` / `disk_size_mb` / `sidecar_path` → `Project.*`
    * `desired_version` / `version_pinned` → `ProjectIntent.*`

  This resource is system-managed (the reconciler / composition expander and the
  backfill write it with `authorize?: false`); operators edit it via the admin
  surface (a later increment).
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  # Per-placement override fields (everything that falls back to Project /
  # ProjectIntent when nil). Excludes the identity keys (project_id /
  # server_name / name), so it doubles as the upsert update-set.
  @override_fields [
    :role,
    :caps,
    :cpu_units,
    :memory_mb,
    :disk_size_mb,
    :sidecar_path,
    :desired_version,
    :version_pinned,
    :health_check_strategy,
    :config
  ]
  @accept_fields [:server_name, :name | @override_fields]

  postgres do
    table "placements"
    repo OpsCenter.Repo

    references do
      reference :project, on_delete: :delete
    end
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :for_project, args: [:project_id]
    define :upsert
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    read :for_project do
      argument :project_id, :uuid, allow_nil?: false
      filter expr(project_id == ^arg(:project_id))
    end

    create :create do
      primary? true
      accept [:project_id | @accept_fields]
    end

    update :update do
      primary? true
      accept @override_fields
    end

    # Idempotent (project, server, name) upsert — used by the backfill and by
    # the composition expander (B-396) when reconciling placements to the spec.
    create :upsert do
      accept [:project_id | @accept_fields]
      upsert? true
      upsert_identity :unique_placement
      upsert_fields @override_fields
    end
  end

  policies do
    # Admin (incl. the system actor) may do anything; everything else is
    # forbidden, so all programmatic control-plane access goes through
    # `authorize?: false` — same posture as the other reconciler resources.
    bypass actor_attribute_equals(:system_role, :admin) do
      authorize_if always()
    end

    policy always() do
      forbid_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :server_name, :string do
      allow_nil? false
      public? true
      description "Which host this placement runs on (e.g. \"server4\")."
    end

    attribute :name, :string do
      allow_nil? false
      public? true

      description ~s{Placement label, unique within (project, server) — e.g. "web", "ingest", "build", "parse".}
    end

    attribute :role, :string do
      public? true
      description "App role for this VM (→ APP_ROLE). nil → derive from Project.config."
    end

    attribute :caps, {:array, :string} do
      public? true
      description "Additive capability overlay (→ APP_CAPS). nil → role default."
    end

    attribute :cpu_units, :integer, public?: true
    attribute :memory_mb, :integer, public?: true
    attribute :disk_size_mb, :integer, public?: true
    attribute :sidecar_path, :string, public?: true

    attribute :desired_version, :string do
      public? true
      description "Per-placement version pin target. nil → ProjectIntent.desired_version."
    end

    attribute :version_pinned, :boolean do
      allow_nil? false
      default false
      public? true

      description "Whether this placement advances independently of the project's rolling deploys."
    end

    attribute :health_check_strategy, :atom do
      constraints one_of: [:http, :heartbeat]
      public? true

      description """
      Per-placement HTTP-serving override (B-409). nil → falls back to the
      owning Project's `health_check_strategy`. For a co-located unified project
      (example_app web + ingest under one `:http` Project), the http-less roles set
      `:heartbeat` here so the HAProxy deriver registers NO `be_<slug>` backend
      for them — only the web placement is an upstream.
      """
    end

    attribute :config, :map do
      allow_nil? false
      default %{}
      public? true

      description "Per-placement env overlay, merged over Project.config (e.g. role-specific vars)."
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      attribute_writable? true
    end
  end

  identities do
    identity :unique_placement, [:project_id, :server_name, :name]
  end
end

defmodule OpsCenter.Planning.Document do
  @moduledoc """
  A planning/operational narrative document as editable data (B-295).

  Promotes the curated corpus — playbook ("the fence"), operational-knowledge,
  project decision docs, top-level design docs, runbooks — from compile-baked
  files to role-gated, servable, revisioned rows. Admins edit; everyone reads;
  external agents (user/mission_user keys) are read-only by policy.

  The `body` is the full markdown verbatim (faithful round-trip, like
  `BacklogItem`). Every update snapshots the prior body into a
  `DocumentRevision`, and re-ingests live into Recollect document memory under
  the **same source id `DocumentSync` uses** (`repo-path:<path>`), so an edit
  updates the existing memory entry rather than duplicating it — which lets the
  compile-baked `DocumentSync` seed be retired later without a memory gap.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Planning,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Planning.Changes.EnqueueDocMemorySync
  alias OpsCenter.Planning.Changes.SnapshotDocumentRevision
  alias OpsCenter.Planning.Validations.NoSecrets

  postgres do
    table "planning_documents"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :by_path, args: [:path]
    define :create
    define :update
    define :upsert, args: [:path]
    define :search
  end

  actions do
    defaults [:read, :destroy]

    read :by_path do
      get_by :path
    end

    read :search do
      argument :query, :string
      argument :category, :string

      filter expr(
               (is_nil(^arg(:query)) or
                  fragment("? ILIKE '%' || ? || '%'", title, ^arg(:query)) or
                  fragment("? ILIKE '%' || ? || '%'", body, ^arg(:query)) or
                  fragment("? ILIKE '%' || ? || '%'", path, ^arg(:query))) and
                 (is_nil(^arg(:category)) or category == ^arg(:category))
             )

      prepare build(sort: [category: :asc, path: :asc])
    end

    create :create do
      primary? true
      accept [:path, :category, :title, :body, :repo]
      validate NoSecrets
      change EnqueueDocMemorySync
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:category, :title, :body, :repo]
      validate NoSecrets
      change SnapshotDocumentRevision
      change EnqueueDocMemorySync
    end

    # Idempotent import path (B-295): trusted bulk, no secret-gate, no revision
    # churn (a revision per import run would be noise).
    create :upsert do
      upsert? true
      upsert_identity :unique_path
      upsert_fields [:category, :title, :body, :repo]
      accept [:path, :category, :title, :body, :repo]
      change EnqueueDocMemorySync
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:platform_role, :user)
      authorize_if actor_attribute_equals(:platform_role, :mission_user)
    end

    # Same admin-only gate as backlog — even the playbook is admin-write only, so
    # an external user/mission_user key can never edit a contract (decision #5).
    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    # Repo-relative path, e.g. "docs/playbook/01-hard-rules.md". The human key.
    attribute :path, :string do
      allow_nil? false
      public? true
    end

    # DocAllowlist category: playbook | operational-knowledge | decision |
    # runbook | incident | design | manifest | project-guide | doc.
    attribute :category, :string do
      public? true
    end

    attribute :title, :string do
      allow_nil? false
      public? true
    end

    attribute :body, :string do
      public? true
    end

    attribute :repo, :string do
      default "ops_center"
      public? true
    end

    timestamps()
  end

  relationships do
    has_many :revisions, OpsCenter.Planning.DocumentRevision do
      destination_attribute :document_id
      sort inserted_at: :desc
    end
  end

  identities do
    identity :unique_path, [:path]
  end
end

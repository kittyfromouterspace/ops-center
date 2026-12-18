defmodule OpsCenter.Planning.DocumentRevision do
  @moduledoc """
  Append-only prior-body snapshot of a `Planning.Document` (B-295).

  Every admin edit writes one row capturing the body *before* the change, the
  actor, and when — so the markdown export's git history is backed by a DB audit
  trail, and a contract edit (e.g. to the playbook) is always reversible/
  attributable. Immutable: only `:create` and `:read` are exposed.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Planning,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "planning_document_revisions"
    repo OpsCenter.Repo

    references do
      reference :document, on_delete: :delete
    end
  end

  code_interface do
    define :create
    define :for_document, args: [:document_id]
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:document_id, :actor_id, :prior_body, :prior_title]
    end

    read :for_document do
      argument :document_id, :uuid, allow_nil?: false
      filter expr(document_id == ^arg(:document_id))
      prepare build(sort: [inserted_at: :desc])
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

    policy action_type(:create) do
      authorize_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :document_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :actor_id, :uuid do
      public? true
    end

    attribute :prior_body, :string do
      public? true
    end

    attribute :prior_title, :string do
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :document, OpsCenter.Planning.Document do
      define_attribute? false
      source_attribute :document_id
    end
  end
end

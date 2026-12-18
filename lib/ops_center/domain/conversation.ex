defmodule OpsCenter.Domain.Conversation do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "agent_conversations"
    repo OpsCenter.Repo

    custom_indexes do
      index [:status]
    end
  end

  code_interface do
    define :create_conversation, action: :create
    define :list_active, action: :list_active
    define :archive, action: :archive
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:title, :metadata]
    end

    update :update do
      primary? true
      accept [:title, :status, :metadata]
    end

    update :archive do
      change set_attribute(:status, "archived")
    end

    read :list_active do
      filter expr(status == "active")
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
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :title, :string do
      public? true
    end

    attribute :status, :string do
      default "active"
      allow_nil? false
      public? true
    end

    attribute :metadata, :map do
      default %{}
      public? true
    end

    timestamps()
  end

  relationships do
    has_many :messages, OpsCenter.Domain.Message
  end
end

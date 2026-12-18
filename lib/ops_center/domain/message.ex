defmodule OpsCenter.Domain.Message do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "agent_messages"
    repo OpsCenter.Repo

    custom_indexes do
      index [:conversation_id]
      index [:inserted_at]
    end
  end

  code_interface do
    define :create_message, action: :create
    define :list_for_conversation, args: [:conversation_id]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:role, :content, :metadata, :conversation_id]
    end

    read :list_for_conversation do
      argument :conversation_id, :uuid, allow_nil?: false
      filter expr(conversation_id == ^arg(:conversation_id))
      prepare build(sort: [inserted_at: :asc])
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

    attribute :role, :string do
      allow_nil? false
      public? true
    end

    attribute :content, :string do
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
    belongs_to :conversation, OpsCenter.Domain.Conversation do
      allow_nil? false
    end
  end
end

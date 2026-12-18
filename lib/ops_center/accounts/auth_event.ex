defmodule OpsCenter.Accounts.AuthEvent do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "auth_events"
    repo OpsCenter.Repo
  end

  code_interface do
    define :log_event, action: :create
    define :list_for_user, action: :list_for_user, args: [:user_id]
  end

  actions do
    defaults [:read]

    create :create do
      accept [:user_id, :event_type, :ip_address, :user_agent, :metadata]
    end

    read :list_for_user do
      argument :user_id, :uuid, allow_nil?: false
      filter expr(user_id == ^arg(:user_id))
      prepare build(sort: [inserted_at: :desc], limit: 50)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if relates_to_actor_via(:user)
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :event_type, :string do
      allow_nil? false
      public? true
    end

    attribute :ip_address, :string do
      public? true
    end

    attribute :user_agent, :string do
      public? true
    end

    attribute :metadata, :map do
      default %{}
      public? true
    end

    attribute :user_id, :uuid

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :user, OpsCenter.Accounts.User do
      attribute_writable? true
      define_attribute? false
    end
  end
end

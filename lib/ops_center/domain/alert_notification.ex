defmodule OpsCenter.Domain.AlertNotification do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "alert_notifications"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :create
  end

  actions do
    defaults [:read]

    create :create do
      accept [
        :channel,
        :recipient,
        :sent_at,
        :notification_type,
        :alert_id
      ]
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

    policy action_type(:create) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :channel, :atom do
      constraints one_of: [:email, :discord]
      default :discord
      public? true
    end

    attribute :recipient, :string do
      allow_nil? false
      public? true
    end

    attribute :sent_at, :utc_datetime do
      public? true
    end

    attribute :notification_type, :atom do
      constraints one_of: [:alert_fired, :alert_resolved]
      allow_nil? false
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :alert, OpsCenter.Domain.Alert do
      allow_nil? false
    end

    belongs_to :project, OpsCenter.Domain.Project
  end
end

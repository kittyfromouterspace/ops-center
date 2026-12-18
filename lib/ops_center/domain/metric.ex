defmodule OpsCenter.Domain.Metric do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "metrics"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :time_range, args: [:start_time, :end_time]
    define :create
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :metric_type,
        :value,
        :unit,
        :recorded_at,
        :labels,
        :server_id,
        :vm_id
      ]
    end

    read :time_range do
      argument :start_time, :utc_datetime, allow_nil?: false
      argument :end_time, :utc_datetime, allow_nil?: false

      argument :metric_type, :atom do
        constraints one_of: [
                      :cpu,
                      :memory,
                      :disk,
                      :network,
                      :request_rate,
                      :swap,
                      :load,
                      :muc_rooms
                    ]
      end

      filter expr(recorded_at >= ^arg(:start_time) and recorded_at <= ^arg(:end_time))

      # B-2479: `metric_type` was declared but never applied, so `query_metrics`
      # returned every type whatever the caller asked for. Absent = all types.
      filter expr(is_nil(^arg(:metric_type)) or metric_type == ^arg(:metric_type))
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

    policy action_type([:create, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :metric_type, :atom do
      constraints one_of: [
                    :cpu,
                    :memory,
                    :disk,
                    :network,
                    :request_rate,
                    :swap,
                    :load,
                    :muc_rooms
                  ]

      public? true
    end

    attribute :value, :float do
      public? true
    end

    attribute :unit, :string do
      public? true
    end

    attribute :recorded_at, :utc_datetime do
      public? true
    end

    attribute :labels, :map do
      default %{}
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :server, OpsCenter.Domain.Server
    belongs_to :vm, OpsCenter.Domain.Vm
    belongs_to :project, OpsCenter.Domain.Project
  end
end

defmodule OpsCenter.Domain.HealthCheck do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "health_checks"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :latest
    define :for_project, args: [:project_id]
    define :create
    define :upsert_by_probe_id
    define :upsert_app_health
    define :upsert_probe_sample
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :name,
        :check_type,
        :status,
        :output,
        :checked_at,
        :response_time_ms,
        :probe_id,
        :server_id,
        :vm_id
      ]
    end

    create :upsert_by_probe_id do
      accept [
        :name,
        :check_type,
        :status,
        :output,
        :checked_at,
        :probe_id,
        :server_id
      ]

      upsert? true
      upsert_identity :unique_probe_id
      upsert_fields [:status, :output, :checked_at]
    end

    # B-2524: a recurring external probe that keeps its latency and per-sample
    # state (the object-store probe's consecutive-failure counter) on its ONE row.
    create :upsert_probe_sample do
      accept [
        :name,
        :check_type,
        :status,
        :output,
        :checked_at,
        :response_time_ms,
        :probe_id,
        :metadata
      ]

      upsert? true
      upsert_identity :unique_probe_id
      upsert_fields [:name, :status, :output, :checked_at, :response_time_ms, :metadata]
    end

    create :upsert_app_health do
      accept [
        :name,
        :check_type,
        :status,
        :output,
        :checked_at,
        :response_time_ms,
        :metadata,
        :project_id
      ]

      upsert? true
      upsert_identity :unique_project_health
      upsert_fields [:status, :output, :checked_at, :response_time_ms, :metadata]
    end

    read :latest do
      prepare build(sort: [checked_at: :desc], limit: 1)
    end

    read :for_project do
      argument :project_id, :uuid, allow_nil?: false

      filter expr(project_id == ^arg(:project_id))
      prepare build(sort: [checked_at: :desc], limit: 1)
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

    policy action(:upsert_app_health) do
      description "Allow background health checker job (no actor)"
      authorize_if always()
    end

    policy action(:for_project) do
      authorize_if actor_present()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      public? true
    end

    attribute :check_type, :atom do
      constraints one_of: [:http, :tcp, :script]
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:passing, :warning, :critical]
      public? true
    end

    attribute :output, :string do
      public? true
    end

    attribute :checked_at, :utc_datetime do
      public? true
    end

    attribute :response_time_ms, :integer do
      public? true
    end

    # Stable per-probe identity, so a recurring external probe upserts its ONE
    # row instead of appending a new check every tick.
    #
    # Was `consul_check_id` until B-867. Consul has not run in this fleet since
    # the 2026-06-17 decommission, but this column was never Consul-specific in
    # practice — every non-null value in production is an `chat-c2s-<server>`
    # id minted by the retired XMPP HealthProbe (B-1063), which adopted the Consul-shaped
    # upsert simply because it was the one that keyed on a stable string. Renamed
    # rather than dropped: the mechanism is live and correct, only its name was
    # archaeology.
    attribute :probe_id, :string do
      public? true

      description "Stable id for a recurring external probe (e.g. chat-c2s-server4); the upsert key."
    end

    attribute :metadata, :map do
      default %{}
      public? true

      description "Rich health data from OpsCenter.Runtime.HealthPlug (vm stats, cluster info, custom checks)"
    end

    timestamps()
  end

  relationships do
    belongs_to :server, OpsCenter.Domain.Server
    belongs_to :vm, OpsCenter.Domain.Vm
    belongs_to :project, OpsCenter.Domain.Project
  end

  identities do
    identity :unique_probe_id, [:probe_id]
    identity :unique_project_health, [:project_id, :check_type]
  end
end

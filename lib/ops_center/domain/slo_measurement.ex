defmodule OpsCenter.Domain.SloMeasurement do
  @moduledoc """
  Persisted SLI bucket data.

  One row per `(sli_key, scope, bucket_start)` tuple. Populated by the
  `Telemetry.Poller` flush from `SliWindow` ETS tables every 10 seconds.
  Used for:

    1. Historical burn-rate queries (weekly noise report)
    2. Standby node rehydration on leader promotion (§11.4)
    3. Long-term SLO attainment calculations

  ## Design

  The in-memory `SliWindow` ETS tables hold the last N minutes for fast
  alerting. This table holds the same data durably. On leader promotion
  the standby reads the last `rehydration_minutes` of rows and rebuilds
  its ETS cache.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "slo_measurements"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :upsert
    define :for_sli_and_window
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :sli_key,
        :scope,
        :bucket_start,
        :good_events,
        :total_events
      ]
    end

    create :upsert do
      accept [
        :sli_key,
        :scope,
        :bucket_start,
        :good_events,
        :total_events
      ]

      upsert? true
      upsert_identity :sli_scope_bucket

      upsert_fields [
        :good_events,
        :total_events
      ]
    end

    read :for_sli_and_window do
      argument :sli_key, :string, allow_nil?: false
      argument :since, :utc_datetime, allow_nil?: false

      filter expr(sli_key == ^arg(:sli_key) and bucket_start >= ^arg(:since))

      prepare build(sort: [bucket_start: :asc])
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
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :sli_key, :string do
      allow_nil? false
      public? true
    end

    attribute :scope, :string do
      allow_nil? false
      public? true
    end

    attribute :bucket_start, :utc_datetime do
      allow_nil? false
      public? true
    end

    attribute :good_events, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :total_events, :integer do
      allow_nil? false
      default 0
      public? true
    end

    timestamps()
  end

  identities do
    identity :sli_scope_bucket, [:sli_key, :scope, :bucket_start]
  end
end

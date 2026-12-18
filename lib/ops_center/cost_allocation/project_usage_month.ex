defmodule OpsCenter.CostAllocation.ProjectUsageMonth do
  @moduledoc """
  One project's compute usage for one closed billing month: the persisted form
  of `Aggregator.usage_by_project/2` (2026-11-07, retention for
  `replica_usage_samples`).

  `cost_allocations` keeps the month per MISSION GROUP. `project_usage_monthly`
  answers per PROJECT, and before this table it re-aggregated raw samples for
  any month asked, which is the only reason those samples were kept for 13
  months (2.49M rows, 906 MB by November, growing ~620k rows a month). Storing
  the per-project month lets the raw series go after `@raw_retention_days` in
  `Jobs.ReplicaUsageSamplePruner`.

  Written two ways, both idempotent on `(period_start, slug)`:

    * `Jobs.CostAllocationRollup` on the 1st, from raw, for the month it bills;
    * `Jobs.ReplicaUsageSamplePruner`, for every closed month it is about to
      delete raw rows from that has none yet. Nothing is ever pruned before
      its month is stored.

  Only CLOSED months are stored: the in-progress month is always computed live.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.CostAllocation,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "project_usage_months"
    repo OpsCenter.Repo
  end

  code_interface do
    define :for_period, args: [:period_start]
    define :upsert
  end

  actions do
    defaults [:read]

    read :for_period do
      argument :period_start, :date, allow_nil?: false
      filter expr(period_start == ^arg(:period_start))
      prepare build(sort: [cpu_seconds: :desc])
    end

    create :upsert do
      accept [
        :period_start,
        :slug,
        :mission_group,
        :cpu_seconds,
        :mem_footprint_mb,
        :mean_mem_anon_mb,
        :peak_mem_mb,
        :read_bytes,
        :write_bytes,
        :sample_count
      ]

      upsert? true
      upsert_identity :unique_period_slug

      upsert_fields [
        :mission_group,
        :cpu_seconds,
        :mem_footprint_mb,
        :mean_mem_anon_mb,
        :peak_mem_mb,
        :read_bytes,
        :write_bytes,
        :sample_count,
        :updated_at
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
      authorize_if actor_attribute_equals(:platform_role, :user)
    end

    policy action_type(:create) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :period_start, :date do
      allow_nil? false
      public? true
      description "First day of the billing month (UTC)."
    end

    attribute :slug, :string, allow_nil?: false, public?: true
    attribute :mission_group, :string, allow_nil?: false, public?: true
    attribute :cpu_seconds, :float, allow_nil?: false, default: 0.0, public?: true
    attribute :mem_footprint_mb, :float, allow_nil?: false, default: 0.0, public?: true
    attribute :mean_mem_anon_mb, :float, allow_nil?: false, default: 0.0, public?: true
    attribute :peak_mem_mb, :float, allow_nil?: false, default: 0.0, public?: true
    attribute :read_bytes, :integer, allow_nil?: false, default: 0, public?: true
    attribute :write_bytes, :integer, allow_nil?: false, default: 0, public?: true
    attribute :sample_count, :integer, allow_nil?: false, default: 0, public?: true

    timestamps()
  end

  identities do
    identity :unique_period_slug, [:period_start, :slug]
  end
end

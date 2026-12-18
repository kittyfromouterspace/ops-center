defmodule OpsCenter.CostAllocation.CostAllocation do
  @moduledoc """
  B-671 (epic B-668): one persisted monthly recharge record per (mission_group,
  period). The audit trail behind a graduated entity's invoice.

  Written by `OpsCenter.Jobs.CostAllocationRollup` (Oban, monthly + on-demand),
  which reduces `replica_usage_samples` (B-670) over the month, applies the cost
  model (`OpsCenter.CostAllocation.CostModel` — compute pool split by RAM-weighted
  usage share, Meilisearch carved to example_app, incubating/control-plane absorbed),
  and upserts a row per mission_group. Idempotent on `(mission_group, period_start)`
  so a re-run (correcting the pool total, or a late close) overwrites in place.

  `monthly_cost_cents` is the **recharge** amount — 0 for an absorbed group. The
  raw computed share (pre-absorption), the weight basis, and the member breakdown
  live in `source_snapshot_json` for transparency.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.CostAllocation,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "cost_allocations"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :for_period, args: [:period_start]
    define :upsert
  end

  actions do
    defaults [:read, :destroy]

    read :for_period do
      argument :period_start, :date, allow_nil?: false
      filter expr(period_start == ^arg(:period_start))
    end

    create :upsert do
      accept [
        :mission_group,
        :period_start,
        :period_end,
        :cpu_seconds,
        :mem_footprint_mb,
        :mean_mem_anon_mb,
        :peak_mem_mb,
        :read_bytes,
        :write_bytes,
        :monthly_cost_cents,
        :currency,
        :source_snapshot_json
      ]

      upsert? true
      upsert_identity :unique_group_period

      upsert_fields [
        :period_end,
        :cpu_seconds,
        :mem_footprint_mb,
        :mean_mem_anon_mb,
        :peak_mem_mb,
        :read_bytes,
        :write_bytes,
        :monthly_cost_cents,
        :currency,
        :source_snapshot_json,
        :updated_at
      ]
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    # Cost data is fleet-financial; any authenticated operator (admin/user) may
    # read. Membership-scoped users see all groups' rollups (the invoice picture
    # is a whole-fleet artifact, not per-project data).
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if actor_attribute_equals(:platform_role, :user)
    end

    policy action_type([:create, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :mission_group, :string do
      allow_nil? false
      public? true

      description "Rollup dimension — a product-family slug, or a project slug for ungrouped projects (COALESCE(mission_group, slug))."
    end

    attribute :period_start, :date do
      allow_nil? false
      public? true
      description "First day of the billing month (UTC)."
    end

    attribute :period_end, :date do
      allow_nil? false
      public? true
      description "First day of the following month (exclusive upper bound)."
    end

    attribute :cpu_seconds, :float do
      public? true

      description "Total CPU-seconds consumed by the group in the period (sum of per-replica cgroup usage_usec deltas / 1e6)."
    end

    attribute :mem_footprint_mb, :float do
      public? true

      description "The group's RAM footprint (MB): Σ over its replicas of each replica's mean cgroup memory.current. The compute-pool split weight (comparable to the epic's declared-RAM share)."
    end

    attribute :mean_mem_anon_mb, :float do
      public? true
      description "Mean cgroup anon (true RSS, MB) across the group's replicas."
    end

    attribute :peak_mem_mb, :float do
      public? true
      description "Peak cgroup memory (MB) any of the group's replicas reached in the period."
    end

    attribute :read_bytes, :integer do
      public? true
      description "Total cgroup IO read bytes (sum of per-replica deltas)."
    end

    attribute :write_bytes, :integer do
      public? true
      description "Total cgroup IO write bytes (sum of per-replica deltas)."
    end

    attribute :monthly_cost_cents, :integer do
      allow_nil? false
      default 0
      public? true

      description "The recharge amount in minor units of `currency`. 0 for an absorbed group (the operator pays)."
    end

    attribute :currency, :string do
      allow_nil? false
      default "EUR"
      public? true
    end

    attribute :source_snapshot_json, :map do
      default %{}
      public? true

      description "The full computation record: pool sizes, weight basis, raw share, pre-absorption cost, absorbed?, per-member usage — everything needed to defend the number."
    end

    timestamps()
  end

  identities do
    identity :unique_group_period, [:mission_group, :period_start]
  end
end

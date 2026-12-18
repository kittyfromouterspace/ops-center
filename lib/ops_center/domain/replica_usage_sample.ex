defmodule OpsCenter.Domain.ReplicaUsageSample do
  @moduledoc """
  B-670 (epic B-668, fleet cost allocation): an append-only time-series of one
  replica's host-charged cgroup consumption, snapshotted once per minute.

  `ReplicaState` is upserted **in place** on every heartbeat (identity
  `[:project_id, :server_id, :placement_name]`) — only the LATEST cgroup snapshot
  ever exists there. Monthly per-project CPU-seconds / mean memory / IO bytes
  therefore cannot be computed from it after the fact; the history is gone. This
  table is that history: the raw input the cost-allocation aggregator (B-671)
  reduces into monthly recharge numbers.

  ## Which fields, and how B-671 reduces them

  The cgroup counters are of two kinds (manifest §3.3, B-117):

    * **Cumulative** — `cgroup_cpu_usage_usec`, `cgroup_io_read_bytes`,
      `cgroup_io_write_bytes`, `cgroup_oom_kill`. The aggregator takes a delta
      (`MAX - MIN`) over the billing window. NB the counter resets to 0 when the
      VM restarts (fresh cgroup), so a within-window restart under-counts by the
      pre-restart tail — acceptable for a monthly recharge; a per-restart
      accumulation is a future refinement, not a v1 need.
    * **Instantaneous** — `cgroup_mem_used_mb` (the host reservation — the
      cost-relevant memory figure; see the ticket note re: the
      Firecracker-anon-over-reporting caveat being a *pressure*-alert concern, not
      a cost one), `cgroup_mem_anon_mb`, `cgroup_mem_peak_mb`. The aggregator
      averages / peaks these.

  ## Single writer

  `OpsCenter.Jobs.SampleReplicaUsage` (Oban, every minute). Because ops_center's
  Oban leader is elected over distributed Erlang (`Oban.Peers.Global`), the cron
  fires on exactly one node — so this is precisely **one sample per
  (replica, minute) cluster-wide**, with zero cost on the heartbeat hot path (the
  worker reads the already-persisted `replica_states` snapshot; the heartbeat
  controller is untouched). This is a deliberate refinement of the ticket's
  option (a)/(b): an Oban minute-cron is cheaper on the hot path than a
  PubSub-subscriber that loads a row per broadcast, and is exactly-once
  cluster-wide without any in-memory throttle to lose on restart.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "replica_usage_samples"
    repo OpsCenter.Repo

    custom_indexes do
      # Per-project time-window scans (the aggregator groups by project over a month).
      index [:project_id, :sampled_at]
      # Retention pruning + fleet-wide time-window queries.
      index [:sampled_at]
    end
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
        :project_id,
        :server_id,
        :placement_name,
        :sampled_at,
        :cgroup_cpu_usage_usec,
        :cgroup_mem_used_mb,
        :cgroup_mem_anon_mb,
        :cgroup_mem_peak_mb,
        :cgroup_io_read_bytes,
        :cgroup_io_write_bytes,
        :cgroup_oom_kill,
        # B-2745: PSI pressure copied at sample time.
        :psi_cpu_some_avg10,
        :psi_mem_some_avg10,
        :psi_io_some_avg10
      ]

      # Idempotent on the identity so an Oban retry (or the astronomically-rare
      # two-ticks-same-second case) cannot double-insert. The single writer + a
      # 60s leader cron mean a conflict essentially never happens; upsert is
      # purely defensive.
      upsert? true
      upsert_identity :unique_sample
    end

    read :time_range do
      argument :start_time, :utc_datetime_usec, allow_nil?: false
      argument :end_time, :utc_datetime_usec, allow_nil?: false

      # Half-open [start, end) — matches the aggregator's month window.
      filter expr(sampled_at >= ^arg(:start_time) and sampled_at < ^arg(:end_time))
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

    # Mirrors ReplicaState.placement_name (B-396) — "default" for a single-VM
    # project; a named placement ("web"/"ingest"/…) for co-located same-slug VMs.
    attribute :placement_name, :string do
      default "default"
      allow_nil? false
      public? true
    end

    attribute :sampled_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "When this sample was taken (the worker truncates to the second)."
    end

    attribute :cgroup_cpu_usage_usec, :integer do
      public? true

      description "cgroup cpu.stat usage_usec, cumulative. CPU-seconds = (MAX-MIN)/1e6 over the window."
    end

    attribute :cgroup_mem_used_mb, :integer do
      public? true

      description "cgroup memory.current in MB — the host reservation; the cost-relevant memory figure."
    end

    attribute :cgroup_mem_anon_mb, :integer do
      public? true
      description "cgroup memory.stat anon in MB — true RSS."
    end

    attribute :cgroup_mem_peak_mb, :integer do
      public? true
      description "cgroup memory.peak in MB (high-water mark)."
    end

    attribute :cgroup_io_read_bytes, :integer do
      public? true
      description "cgroup io.stat rbytes summed across devices, cumulative."
    end

    attribute :cgroup_io_write_bytes, :integer do
      public? true
      description "cgroup io.stat wbytes summed across devices, cumulative."
    end

    attribute :cgroup_oom_kill, :integer do
      public? true
      description "Cumulative memory.events oom_kill count."
    end

    # B-2745: PSI pressure copied from replica_states at sample time — the
    # history the metric-anomaly detector baselines against (psi_* on
    # replica_states is current-only).
    attribute :psi_cpu_some_avg10, :float do
      public? true
      description "CPU PSI some avg10 at sample time."
    end

    attribute :psi_mem_some_avg10, :float do
      public? true
      description "Memory PSI some avg10 at sample time."
    end

    attribute :psi_io_some_avg10, :float do
      public? true
      description "IO PSI some avg10 at sample time."
    end

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      public? true
    end

    belongs_to :server, OpsCenter.Domain.Server do
      allow_nil? false
      public? true
    end
  end

  identities do
    # One sample per replica per instant. Part of the create upsert target.
    identity :unique_sample, [:project_id, :server_id, :placement_name, :sampled_at]
  end
end

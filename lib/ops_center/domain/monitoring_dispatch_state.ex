defmodule OpsCenter.Domain.MonitoringDispatchState do
  @moduledoc """
  When a full monitoring evaluate+dispatch last COMPLETED, cluster-wide (B-875).

  One upserted row, keyed on a fixed `scope` string. `MonitoringTick` writes it
  after `Monitoring.dispatch/1` returns; `Monitoring.DispatchWatchdog` reads it
  to decide whether the alerting path has gone silent.

  ## Why this exists rather than a node-local clock

  The deadman used to key on `[:ops_center, :monitoring, :dispatched]` telemetry
  held in `DispatchWatchdog`'s own GenServer state. `:telemetry` handlers are
  node-local, so a node's clock only advanced when the tick executed on THAT
  node. That was sound while only the leader dispatched — the watchdog's
  moduledoc said so explicitly — and B-831 deleted that premise when it removed
  the leader gate from `MonitoringTick` so whichever node dequeues does the work.

  After B-831 the leader's clock advanced only on the ticks the leader happened
  to win, so a run of ~10 minutes won by the other node read as total silence and
  paged `monitoring_dispatch_stale` at CRITICAL. Observed 2026-08-02 07:54:13
  claiming no dispatch since 07:44:04, while alerts were notified at 07:48:05 and
  resolved at 07:51:04 and 07:52:03 — inside the window it called blind. Roughly
  a daily false page on a healthy fleet.

  This is the deadman: the one alert whose job is to tell you the alerting system
  is dead. It is the last signal that can afford to cry wolf.

  ## Why the database and not PubSub

  A broadcast would also reach every node and needs no table, but it shares fate
  with distribution — a partition would resume the false pages, just more rarely.
  The watchdog already reads the database every check (`Monitoring.alert_active?`)
  and `AlertManager` already writes to it, so keying on a row adds NO new fate
  sharing. It also makes "when did dispatch last complete?" answerable by an
  operator instead of living in process memory on one of two nodes.

  ## Why the real event and not a proxy

  `oban_jobs.completed_at` for `MonitoringTick` is cluster-wide and free, and it
  is deliberately not used. B-447 exists because Oban completion counts looked
  perfectly healthy while zero alerts were being evaluated — a completed tick was
  the exact signal that lied. B-831 removed the early return that made it lie,
  but a deadman should observe the thing it protects, not something that
  correlates with it today. This row is written after dispatch returns, so it
  cannot be advanced by a tick that did nothing.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @global_scope "global"

  postgres do
    table "monitoring_dispatch_state"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :record_dispatch, args: [:dispatched_at, :node_name, :findings_count]
  end

  actions do
    defaults [:read, :destroy]

    read :current do
      description "The single global dispatch-state row, or nothing if a dispatch has never been recorded."
      get? true
      filter expr(scope == ^@global_scope)
    end

    create :record_dispatch do
      description "Record that a full evaluate+dispatch completed."
      accept []

      argument :dispatched_at, :utc_datetime_usec, allow_nil?: false
      argument :node_name, :string, allow_nil?: false
      argument :findings_count, :integer, allow_nil?: false

      upsert? true
      upsert_identity :unique_scope
      upsert_fields [:dispatched_at, :node_name, :findings_count]

      change set_attribute(:scope, @global_scope)
      change set_attribute(:dispatched_at, arg(:dispatched_at))
      change set_attribute(:node_name, arg(:node_name))
      change set_attribute(:findings_count, arg(:findings_count))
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

    policy action_type([:create, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :scope, :string do
      allow_nil? false
      public? true

      description "Fixed discriminator so the table holds exactly one row. Always \"global\" today; a second dispatch path would get its own."
    end

    attribute :dispatched_at, :utc_datetime_usec do
      allow_nil? false
      public? true

      description "When the last full evaluate+dispatch COMPLETED. Written after dispatch/1 returns, so a hung or discarded tick never advances it."
    end

    attribute :node_name, :string do
      public? true

      description "Which node did the work. Diagnostic only — the whole point of B-875 is that the deadman must not care. Useful for confirming ticks alternate."
    end

    attribute :findings_count, :integer do
      public? true
      description "How many findings that dispatch carried. Zero is normal and healthy."
    end

    timestamps()
  end

  identities do
    identity :unique_scope, [:scope]
  end

  def global_scope, do: @global_scope
end

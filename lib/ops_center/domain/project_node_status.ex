defmodule OpsCenter.Domain.ProjectNodeStatus do
  @moduledoc """
  Health of a project NODE — a host owned by one project, off the WireGuard mesh,
  with no fusebox (so it can't ride the normal heartbeat).

  The owning project reports on the node's behalf: it POSTs the node's
  `status.json` to `/api/internal/project_node_status`, one upserted row per
  node here. Without this a node's health is only visible over SSH — a node
  that silently needs a re-login or keeps failing goes unnoticed. The status
  is queryable (MCP tool `project_node_status`); `reported_at` going stale is
  itself a signal — the reporter (or the node) stopped.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "project_node_status"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :latest
    define :upsert_for_node
  end

  actions do
    defaults [:read, :destroy]

    read :latest do
      description "Latest status per project node (one row per node), newest first."
      prepare build(sort: [reported_at: :desc])
    end

    create :upsert_for_node do
      accept [
        :node,
        :project_slug,
        :needs_login,
        :last_success_at,
        :last_run_at,
        :last_error,
        :consecutive_failures,
        :reported_at,
        :report_cadence_seconds,
        :telemetry,
        :last_observed_at,
        :raw
      ]

      upsert? true
      upsert_identity :unique_node

      upsert_fields [
        :project_slug,
        :needs_login,
        :last_success_at,
        :last_run_at,
        :last_error,
        :consecutive_failures,
        :reported_at,
        :report_cadence_seconds,
        :telemetry,
        :last_observed_at,
        :raw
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
    end

    policy action_type([:create, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :node, :string do
      allow_nil? false
      public? true
    end

    attribute :project_slug, :string, public?: true

    # Node status (from the box's status.json).
    attribute :needs_login, :boolean, public?: true
    attribute :last_success_at, :utc_datetime, public?: true
    attribute :last_run_at, :utc_datetime, public?: true
    attribute :last_error, :string, public?: true
    attribute :consecutive_failures, :integer, public?: true

    # When ops_center received this report. Staleness here = the reporter (or the
    # node) stopped.
    attribute :reported_at, :utc_datetime, public?: true

    # How often the reporter expects to send. `reported_at` can only advance
    # that often, so this is the floor for any staleness threshold. Reported by
    # the reporter rather than restated here, so a hand-copied schedule cannot
    # drift from the real one. nil from an older reporter ⇒ use a default.
    attribute :report_cadence_seconds, :integer, public?: true

    # The box's own periodic self-report (progress telemetry), forwarded
    # verbatim.
    attribute :telemetry, :map do
      default %{}
      public? true
    end

    # When the box last demonstrated it was WORKING, from that telemetry — as
    # opposed to `last_run_at`, which is when it last finished a unit of work.
    # The distinction matters for long-running work: `status.json` may only be
    # written when a unit completes (hours apart), so treating `last_run_at` as
    # liveness would need multi-hour windows. Telemetry advances every few
    # minutes, so a stall is visible quickly.
    #
    # nil for a node that publishes no telemetry — liveness then falls back to
    # `last_run_at`, with no per-node special-casing.
    attribute :last_observed_at, :utc_datetime, public?: true

    # Full reported payload (forward-compatible — e.g. chunk-status fields later).
    attribute :raw, :map do
      default %{}
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_node, [:node]
  end
end

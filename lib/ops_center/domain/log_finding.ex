defmodule OpsCenter.Domain.LogFinding do
  @moduledoc """
  Persistent log analysis finding.

  Each row represents a detected issue from the log analysis diagnostic
  layer (B-040). Findings carry evidence (log entries), stack context
  (system state at detection time), and agent-actionable formatted output.

  ## Lifecycle

  - `:new` — detected by the scanner, not yet reviewed
  - `:acknowledged` — operator has seen it
  - `:resolved` — the underlying condition has cleared
  - `:muted` — operator has muted this specific finding

  The Scanner automatically resolves findings when the underlying pattern
  is no longer detected. Operators can also manually resolve or mute.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "log_findings"
    repo OpsCenter.Repo

    identity_wheres_to_sql active_rule_scope: "(status IN ('new', 'acknowledged'))"
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :update
    define :active
    define :by_scope, action: :by_scope
    define :by_rule, action: :by_rule
    define :acknowledge
    define :resolve
    define :mute
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :rule_name,
        :scope_key,
        :severity,
        :status,
        :message,
        :evidence,
        :stack_context,
        :agent_context,
        :metadata,
        :project_id,
        :category
      ]

      change set_attribute(:status, :new)
      change set_attribute(:detected_at, &DateTime.utc_now/0)
    end

    update :update do
      require_atomic? false

      accept [
        :severity,
        :status,
        :message,
        :evidence,
        :stack_context,
        :agent_context,
        :metadata
      ]
    end

    update :acknowledge do
      require_atomic? false

      change set_attribute(:status, :acknowledged)
    end

    update :resolve do
      require_atomic? false

      change set_attribute(:status, :resolved)
      change set_attribute(:resolved_at, &DateTime.utc_now/0)
    end

    update :mute do
      require_atomic? false

      change set_attribute(:status, :muted)
    end

    read :active do
      filter expr(status in [:new, :acknowledged])
      prepare build(sort: [detected_at: :desc])
    end

    read :by_scope do
      argument :scope_key, :string, allow_nil?: false

      filter expr(scope_key == ^arg(:scope_key) and status in [:new, :acknowledged])
      prepare build(sort: [detected_at: :desc])
    end

    read :by_rule do
      argument :rule_name, :atom, allow_nil?: false

      filter expr(rule_name == ^arg(:rule_name) and status in [:new, :acknowledged])
      prepare build(sort: [detected_at: :desc])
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
      # A mission_user sees the ones about a project it belongs to.
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    # Public = visible to the list_log_findings MCP tool (AshAi exposes and
    # filters only public attributes). Until 2026-11-25 only `category` was,
    # so agents got findings with no rule, scope, message or diagnosis, and
    # filtering on rule_name/scope_key/severity (as the tool description says)
    # failed with invalid_argument: 30 of 48 calls in a week. `evidence` and
    # `stack_context` stay private: they hold raw log lines; `agent_context`
    # is the formatted diagnosis.

    attribute :rule_name, :atom do
      allow_nil? false
      public? true
    end

    attribute :scope_key, :string do
      allow_nil? true
      public? true
    end

    attribute :severity, :atom do
      allow_nil? false
      constraints one_of: [:critical, :warning, :info]
      public? true
    end

    attribute :status, :atom do
      allow_nil? false
      default :new
      constraints one_of: [:new, :acknowledged, :resolved, :muted]
      public? true
    end

    attribute :message, :string do
      allow_nil? false
      public? true
    end

    attribute :evidence, :map do
      allow_nil? true
      default %{}
    end

    attribute :stack_context, :map do
      allow_nil? true
      default %{}
    end

    attribute :agent_context, :string do
      allow_nil? true
      public? true
    end

    attribute :metadata, :map do
      allow_nil? true
      default %{}
      public? true
    end

    attribute :detected_at, :utc_datetime do
      allow_nil? false
      default &DateTime.utc_now/0
      public? true
    end

    attribute :resolved_at, :utc_datetime do
      allow_nil? true
    end

    # Same meaning as on `Alert`: what kind of work fixes it.
    attribute :category, :atom do
      constraints one_of: OpsCenter.Monitoring.Category.all()
      allow_nil? true
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    # The project this is about (nil for host/platform), so the board filter
    # that works on alerts works here too.
    belongs_to :project, OpsCenter.Domain.Project do
      public? true
    end
  end

  identities do
    identity :active_rule_scope, [:rule_name, :scope_key] do
      where expr(status in [:new, :acknowledged])
    end
  end
end

defmodule OpsCenter.Domain.AlertSuppression do
  @moduledoc """
  Rule-wide alert suppressions.

  One row per suppression, never mutated. The audit trail survives the
  silence expiring. AlertManager filters findings against active
  suppressions before opening new alerts.

  ## Duration caps

  - 4 hours for non-admin operators
  - 24 hours for admin
  - 7 days only via mix task with written justification

  The expiring suppression emits a notify-tier message 10 min before
  lapsing so the operator can extend deliberately or let it fire.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "alert_suppressions"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :create
    define :active_for_rule
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :rule_module,
        :scope_key,
        :suppressed_until,
        :reason,
        :created_by_user_id
      ]

      validate {OpsCenter.Domain.Validations.SuppressionDurationCap, []}
    end

    read :active_for_rule do
      argument :rule_module, :string, allow_nil?: false
      argument :scope_key, :string, allow_nil?: true

      filter expr(
               rule_module == ^arg(:rule_module) and
                 (is_nil(^arg(:scope_key)) or scope_key == ^arg(:scope_key)) and
                 suppressed_until >= ^DateTime.utc_now()
             )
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

    attribute :rule_module, :string do
      allow_nil? false
      public? true
    end

    attribute :scope_key, :string do
      public? true
    end

    attribute :suppressed_until, :utc_datetime do
      allow_nil? false
      public? true
    end

    attribute :reason, :string do
      allow_nil? false
      public? true
    end

    attribute :created_by_user_id, :uuid do
      public? true
    end

    attribute :expiry_notified_at, :utc_datetime do
      public? true

      description "Set by SuppressionExpiryWarner when it sends the 'expiring in 10 min' notify-tier message"
    end

    timestamps()
  end
end

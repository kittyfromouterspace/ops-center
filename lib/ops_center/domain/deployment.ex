defmodule OpsCenter.Domain.Deployment do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "deployments"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :recent
    define :active
    define :create
    define :update
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :version,
        :status,
        :strategy,
        :triggered_by,
        :started_at,
        :completed_at,
        :duration_seconds,
        :log,
        :error_message,
        :metadata,
        :project_id
      ]

      validate fn changeset, _context ->
        started = Ash.Changeset.get_attribute(changeset, :started_at)
        completed = Ash.Changeset.get_attribute(changeset, :completed_at)

        if started && completed && DateTime.before?(completed, started) do
          {:error, field: :completed_at, message: "must be after started_at"}
        else
          :ok
        end
      end
    end

    update :update do
      require_atomic? false

      accept [
        :version,
        :status,
        :strategy,
        :triggered_by,
        :started_at,
        :completed_at,
        :duration_seconds,
        :log,
        :error_message,
        :metadata
      ]

      validate fn changeset, _context ->
        started = Ash.Changeset.get_attribute(changeset, :started_at)
        completed = Ash.Changeset.get_attribute(changeset, :completed_at)

        if started && completed && DateTime.before?(completed, started) do
          {:error, field: :completed_at, message: "must be after started_at"}
        else
          :ok
        end
      end
    end

    read :recent do
      argument :limit, :integer, default: 20

      prepare build(sort: [started_at: :desc], limit: arg(:limit))
    end

    read :active do
      filter expr(status in [:pending, :building, :deploying])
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

    policy action_type([:create, :update]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      # Project owners, admins, and members can create deployments
      authorize_if expr(
                     exists(
                       project.memberships,
                       user_id == ^actor(:id) and role in [:owner, :admin, :member]
                     )
                   )
    end

    policy action_type(:destroy) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :version, :string do
      allow_nil? false
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:pending, :building, :deploying, :completed, :failed, :rolled_back]
      default :pending
      public? true
    end

    attribute :strategy, :atom do
      constraints one_of: [
                    :self_deploy,
                    :rolling,
                    :blue_green,
                    :canary,
                    :hot_upgrade,
                    :bare_metal,
                    :build_agent_update
                  ]

      default :rolling
      public? true
    end

    attribute :triggered_by, :string do
      public? true
    end

    attribute :started_at, :utc_datetime do
      public? true
    end

    attribute :completed_at, :utc_datetime do
      public? true
    end

    attribute :duration_seconds, :integer do
      public? true
    end

    attribute :log, :string do
      public? true
    end

    attribute :error_message, :string do
      public? true
    end

    attribute :metadata, :map do
      default %{}
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project
  end
end

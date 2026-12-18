defmodule OpsCenter.Domain.MaintenanceWindow do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "maintenance_windows"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :update
    define :destroy
    define :active_for_scope, action: :active_for_scope
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :scheduled_at,
        :duration_minutes,
        :reason,
        :status,
        :affected_servers,
        :created_by_id
      ]

      validate fn changeset, _context ->
        duration = Ash.Changeset.get_attribute(changeset, :duration_minutes)

        if duration && duration <= 0 do
          {:error, field: :duration_minutes, message: "must be positive"}
        else
          :ok
        end
      end
    end

    update :update do
      require_atomic? false

      accept [
        :scheduled_at,
        :duration_minutes,
        :reason,
        :status,
        :affected_servers
      ]

      validate fn changeset, _context ->
        duration = Ash.Changeset.get_attribute(changeset, :duration_minutes)

        if duration && duration <= 0 do
          {:error, field: :duration_minutes, message: "must be positive"}
        else
          :ok
        end
      end
    end

    action :start_maintenance, :map do
      argument :window_id, :uuid, allow_nil?: false

      run fn input, _context ->
        with {:ok, window} when window != nil <-
               Ash.get(__MODULE__, input.arguments.window_id, authorize?: false),
             {:ok, updated} <-
               Ash.update(window, %{status: :in_progress}, authorize?: false) do
          {:ok,
           %{
             id: updated.id,
             status: updated.status,
             scheduled_at: updated.scheduled_at,
             duration_minutes: updated.duration_minutes
           }}
        else
          {:ok, nil} -> {:error, "Window not found"}
          {:error, reason} -> {:error, reason}
        end
      end
    end

    action :end_maintenance, :map do
      argument :window_id, :uuid, allow_nil?: false

      run fn input, _context ->
        with {:ok, window} when window != nil <-
               Ash.get(__MODULE__, input.arguments.window_id, authorize?: false),
             {:ok, updated} <-
               Ash.update(window, %{status: :completed}, authorize?: false) do
          {:ok,
           %{
             id: updated.id,
             status: updated.status
           }}
        else
          {:ok, nil} -> {:error, "Window not found"}
          {:error, reason} -> {:error, reason}
        end
      end
    end

    read :active_for_scope do
      argument :now, :utc_datetime, allow_nil?: false, default: &DateTime.utc_now/0

      filter expr(
               status == :in_progress and
                 scheduled_at <= ^arg(:now)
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
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action([:start_maintenance, :end_maintenance]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :scheduled_at, :utc_datetime do
      allow_nil? false
      public? true
    end

    attribute :duration_minutes, :integer do
      default 60
      public? true
    end

    attribute :reason, :string do
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:scheduled, :in_progress, :completed, :cancelled]
      default :scheduled
      public? true
    end

    attribute :affected_servers, {:array, :string} do
      default []
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :created_by, OpsCenter.Accounts.User
    belongs_to :project, OpsCenter.Domain.Project
  end
end

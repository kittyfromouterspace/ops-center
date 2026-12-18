defmodule OpsCenter.Domain.BuildJob do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "build_jobs"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :update
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :status,
        :log,
        :started_at,
        :completed_at,
        :duration_seconds,
        :project_id
      ]
    end

    update :update do
      accept [
        :status,
        :log,
        :started_at,
        :completed_at,
        :duration_seconds
      ]
    end

    action :cancel, :string do
      argument :job_id, :uuid, allow_nil?: false

      run fn input, _context ->
        case Ash.get(OpsCenter.Domain.BuildJob, input.arguments.job_id, authorize?: false) do
          {:ok, job} ->
            job
            |> Ash.Changeset.for_update(:update, %{
              status: :failed,
              completed_at: DateTime.utc_now()
            })
            |> Ash.update(authorize?: false)

            {:ok, "Build job cancelled"}

          {:error, reason} ->
            {:error, reason}
        end
      end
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

    policy action(:cancel) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :status, :atom do
      constraints one_of: [:pending, :running, :completed, :failed]
      default :pending
      public? true
    end

    attribute :log, :string do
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

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project
  end
end

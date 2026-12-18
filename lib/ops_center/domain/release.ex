defmodule OpsCenter.Domain.Release do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "releases"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :version,
        :commit_sha,
        :commit_message,
        :branch,
        :built_at,
        :size_mb,
        :path,
        :status,
        :metadata,
        :project_id
      ]
    end

    update :update do
      accept [
        :version,
        :commit_sha,
        :commit_message,
        :branch,
        :built_at,
        :size_mb,
        :path,
        :status,
        :metadata
      ]
    end

    action :build, :string do
      argument :project_id, :uuid, allow_nil?: false
      argument :branch, :string, default: "main"

      run fn input, _context ->
        {:ok, "Build initiated for project #{input.arguments.project_id} on branch #{input.arguments.branch}"}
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

    policy action(:build) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :version, :string do
      allow_nil? false
      public? true
    end

    attribute :commit_sha, :string do
      public? true
    end

    attribute :commit_message, :string do
      public? true
    end

    attribute :branch, :string do
      default "main"
      public? true
    end

    attribute :built_at, :utc_datetime do
      public? true
    end

    attribute :size_mb, :integer do
      public? true
    end

    attribute :path, :string do
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:building, :ready, :deployed, :archived]
      default :building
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

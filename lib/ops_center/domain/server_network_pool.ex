defmodule OpsCenter.Domain.ServerNetworkPool do
  @moduledoc """
  Declares the fc-bridge IP pool for one (project, server) pair.

  Pools are assigned during project provisioning and never change.
  Each pool is a /29 subnet (6 usable IPs) on the server's fc-bridge.
  The VM's IP within the pool is derived from its artifact hash.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "server_network_pools"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :for_replica, args: [:project_id, :server_id]
    define :create
    define :update
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [:project_id, :server_id, :base_ip, :prefix_len, :pool_size]
    end

    update :update do
      accept [:base_ip, :prefix_len, :pool_size]
    end

    read :for_replica do
      argument :project_id, :uuid, allow_nil?: false
      argument :server_id, :uuid, allow_nil?: false
      get? true
      filter expr(project_id == ^arg(:project_id) and server_id == ^arg(:server_id))
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :base_ip, :string do
      allow_nil? false
      public? true
      description "First IP of the pool (e.g. '172.20.1.16')"
    end

    attribute :prefix_len, :integer do
      default 29
      allow_nil? false
      public? true
    end

    attribute :pool_size, :integer do
      default 6
      allow_nil? false
      public? true
      description "Number of usable IPs (excluding network and broadcast)"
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
    identity :unique_per_replica, [:project_id, :server_id]
  end
end

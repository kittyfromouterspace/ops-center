defmodule OpsCenter.Domain.ProjectMembership do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "project_memberships"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list_for_project, args: [:project_id]
    define :add_member, action: :create
    define :update_role, args: [:role]
    define :remove_member, action: :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:project_id, :user_id, :role]
    end

    update :update_role do
      accept []

      argument :role, :atom,
        allow_nil?: false,
        constraints: [one_of: [:owner, :admin, :member, :viewer]]

      change set_attribute(:role, arg(:role))
    end

    read :list_for_project do
      argument :project_id, :uuid, allow_nil?: false
      filter expr(project_id == ^arg(:project_id))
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
      authorize_if relates_to_actor_via(:user)
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      # Project owners and admins can manage memberships
      authorize_if expr(
                     exists(
                       project.memberships,
                       user_id == ^actor(:id) and role in [:owner, :admin]
                     )
                   )
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :role, :atom do
      constraints one_of: [:owner, :admin, :member, :viewer]
      default :member
      allow_nil? false
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
    end

    belongs_to :user, OpsCenter.Accounts.User do
      allow_nil? false
    end
  end

  identities do
    identity :unique_project_user, [:project_id, :user_id]
  end
end

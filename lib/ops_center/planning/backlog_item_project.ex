defmodule OpsCenter.Planning.BacklogItemProject do
  @moduledoc """
  Join resource for `BacklogItem` ↔ `OpsCenter.Domain.Project` membership (B-298).

  A backlog ticket belongs to one or more fleet products (example_app,
  other_app, ops_center …); cross-project tickets carry several links.
  This is the structured product dimension that future per-project memory and
  project boundaries key on. FK to the deploy registry gives referential
  integrity; the unique pair stops duplicate links.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Planning,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "backlog_item_projects"
    repo OpsCenter.Repo

    references do
      reference :backlog_item, on_delete: :delete
      reference :project, on_delete: :delete
    end
  end

  actions do
    defaults [:read, :create, :destroy]
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    # B-5423: mirrors BacklogItem. A mission user reads only the links to
    # missions they are a member of.
    policy action_type(:read) do
      authorize_if OpsCenter.Access.Checks.BacklogStaff
      authorize_if expr(exists(project.memberships, user_id == ^actor(:id)))
    end

    # Links are written only via the parent item's manage_relationship.
    policy action_type([:create, :destroy]) do
      authorize_if always()
    end
  end

  attributes do
    uuid_primary_key :id
  end

  relationships do
    belongs_to :backlog_item, OpsCenter.Planning.BacklogItem do
      allow_nil? false
      primary_key? false
    end

    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      primary_key? false
    end
  end

  identities do
    identity :unique_link, [:backlog_item_id, :project_id]
  end
end

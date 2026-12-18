defmodule OpsCenter.Domain.AlertAffectedProject do
  @moduledoc """
  A project that should SEE an alert, and why.

  `Alert.project_id` is the one owner (whose thing is broken). This is the wider
  audience: the owner itself (`:owner`), a project sharing the broken thing such
  as a database (`:shared`), or a project with a replica on the host an
  unowned host alert is about (`:host`). Read policy and delivery both key on
  this set, so "members of an affected project" is one join, not three rules.

  Written only by `OpsCenter.Monitoring` on upsert (recomputed every time, so it
  follows VMs as they move between hosts).
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "alert_affected_projects"
    repo OpsCenter.Repo

    # The read policy walks project → memberships; the identity covers alert_id.
    custom_indexes do
      index [:project_id]
    end

    references do
      reference :alert, on_delete: :delete
      reference :project, on_delete: :delete
    end
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:alert_id, :project_id, :via]
    end

    update :set_via do
      accept [:via]
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :via, :atom do
      constraints one_of: [:owner, :shared, :host]
      allow_nil? false
      default :owner
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :alert, OpsCenter.Domain.Alert do
      allow_nil? false
      public? true
    end

    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_alert_project, [:alert_id, :project_id]
  end
end

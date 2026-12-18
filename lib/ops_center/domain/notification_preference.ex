defmodule OpsCenter.Domain.NotificationPreference do
  @moduledoc """
  What a person wants pushed to them (B-2317).

  One row per `(user, project)`; `project_id = nil` is the user's default for
  every project. A project row overrides the default for alerts about that
  project. No row at all means the defaults in `OpsCenter.Notifications.Audience`.

    * `min_tier` — the quietest alert tier that still reaches the phone:
      `:notify` (default), `:page` (only the urgent ones), or `:off`.
    * `categories` — only these categories (`OpsCenter.Monitoring.Category`);
      `nil` means all.
    * `include_affected` — also push alerts the project is only AFFECTED by (an
      unowned alert on a host it runs on). Off by default: the board shows them,
      the phone does not.

  Preferences shape PUSH only. The board (what you can see) is the read policy
  on `Alert`; Discord is per project channel, not per person.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "notification_preferences"
    repo OpsCenter.Repo

    references do
      reference :user, on_delete: :delete
      reference :project, on_delete: :delete
    end
  end

  @tiers [:page, :notify, :off]

  @doc "Valid `min_tier` values, loudest-only first."
  def tiers, do: @tiers

  code_interface do
    define :set
  end

  actions do
    defaults [:read, :destroy]

    create :set do
      description "Create or replace the caller's preference for one project (or, with no project, their default)."

      accept [:project_id, :categories, :min_tier, :include_affected]

      upsert? true
      upsert_identity :one_per_user_project
      upsert_fields [:categories, :min_tier, :include_affected]

      # Always the caller's own row: the actor IS the owner.
      change relate_actor(:user)
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if expr(user_id == ^actor(:id))
    end

    # `relate_actor` pins the row to the caller, so any signed-in user may set
    # their own.
    policy action_type(:create) do
      authorize_if actor_present()
    end

    policy action_type(:destroy) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if expr(user_id == ^actor(:id))
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :categories, {:array, :atom} do
      constraints items: [one_of: OpsCenter.Monitoring.Category.all()]
      allow_nil? true
      public? true
    end

    attribute :min_tier, :atom do
      constraints one_of: @tiers
      allow_nil? false
      default :notify
      public? true
    end

    attribute :include_affected, :boolean do
      allow_nil? false
      default false
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :user, OpsCenter.Accounts.User do
      allow_nil? false
      public? true
    end

    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? true
      public? true
    end
  end

  identities do
    # PG15+ NULLS NOT DISTINCT: one default row (project nil) per user.
    identity :one_per_user_project, [:user_id, :project_id], nils_distinct?: false
  end
end

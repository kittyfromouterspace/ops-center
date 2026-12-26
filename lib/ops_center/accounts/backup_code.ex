defmodule OpsCenter.Accounts.BackupCode do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "backup_codes"
    repo OpsCenter.Repo
  end

  code_interface do
    define :create_code, action: :create
    define :list_for_user, action: :list_for_user, args: [:user_id]
    define :use_code, action: :use_code
    define :delete_for_user, action: :delete_for_user
  end

  actions do
    create :create do
      accept [:user_id, :code_hash]
    end

    read :list_for_user do
      argument :user_id, :uuid, allow_nil?: false
      filter expr(user_id == ^arg(:user_id) and is_nil(used_at))
    end

    read :read do
      primary? true
    end

    # B-5392: this action could not run at all (an atomic update needs a
    # primary read action, and there was none), so a backup code was accepted
    # and never marked as used. The filter makes the update match an unused
    # code only: of two requests with the same code, one gets a stale-record
    # error.
    update :use_code do
      accept []
      change filter(expr(is_nil(used_at)))
      change set_attribute(:used_at, &DateTime.utc_now/0)
    end

    destroy :delete_for_user do
      require_atomic? false
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if relates_to_actor_via(:user)
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :code_hash, :string do
      allow_nil? false
    end

    attribute :used_at, :utc_datetime_usec

    attribute :user_id, :uuid do
      allow_nil? false
    end

    timestamps()
  end

  relationships do
    belongs_to :user, OpsCenter.Accounts.User do
      attribute_writable? true
      define_attribute? false
    end
  end
end

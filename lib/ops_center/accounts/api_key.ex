defmodule OpsCenter.Accounts.ApiKey do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "api_keys"
    repo OpsCenter.Repo
  end

  code_interface do
    define :create, args: [:user_id]
    define :list, action: :read
    define :revoke
    define :touch_last_used
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [:user_id, :label, :expires_at]

      change {AshAuthentication.Strategy.ApiKey.GenerateApiKey, prefix: :opscenter, hash: :api_key_hash}
    end

    update :revoke do
      accept []
      change set_attribute(:revoked_at, &DateTime.utc_now/0)

      # B-3023: a revoked key must not leave a live API socket connected.
      # Every UI/API revoke path goes through this action, so hooking it here
      # covers them all (no caller-specific wiring to drift). The change is
      # atomic-capable so User.reject_user's bulk revocation still works.
      change {OpsCenter.Changes.DisconnectApiSockets, user_id_field: :user_id}
    end

    # Stamped on each successful API-key authentication (see
    # OpsCenterWeb.Plugs.StampApiKeyUsage). System action — the caller runs it
    # with `authorize?: false`; there is no actor on the auth path yet.
    update :touch_last_used do
      accept []
      change set_attribute(:last_used_at, &DateTime.utc_now/0)
    end
  end

  policies do
    bypass always() do
      authorize_if AshAuthentication.Checks.AshAuthenticationInteraction
    end

    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if relates_to_actor_via(:user)
    end

    policy action_type([:create, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if expr(user_id == ^actor(:id))
    end

    policy action(:revoke) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if relates_to_actor_via(:user)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :api_key_hash, :binary do
      allow_nil? false
      sensitive? true
    end

    attribute :label, :string do
      public? true
      description "Human-readable label for this API key (e.g. 'Claude Desktop', 'CI/CD')"
    end

    attribute :expires_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :revoked_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :last_used_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "Last time this key successfully authenticated (e.g. an MCP request)"
    end

    timestamps()
  end

  relationships do
    belongs_to :user, OpsCenter.Accounts.User do
      allow_nil? false
    end
  end

  calculations do
    calculate :valid,
              :boolean,
              expr(is_nil(revoked_at) and (is_nil(expires_at) or expires_at > now()))
  end

  identities do
    identity :unique_api_key, [:api_key_hash]
  end
end

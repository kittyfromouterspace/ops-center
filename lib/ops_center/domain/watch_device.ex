defmodule OpsCenter.Domain.WatchDevice do
  @moduledoc """
  B-3014: a Garmin watch paired to an operator's account.

  The watch talks to `/api/v1/watch/*` with a bearer token minted at pairing
  time. Only the SHA-256 hash of the token is stored; the plaintext exists on
  the pairing row for at most five minutes (until the watch's first poll) and
  is never readable through any API.

  A watch token is deliberately NOT a general API credential: it authenticates
  only on the `:watch_api` pipeline, so a lost watch cannot read the fleet,
  the backlog, or anything else. Revocation is a soft delete (`revoked_at`) so
  a mistyped or lost device stays auditable.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "watch_devices"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :register, args: [:user_id, :label, :expires_at]
    define :revoke
    define :touch_last_seen
  end

  actions do
    defaults [:read, :destroy]

    create :register do
      description """
      Mint a watch device and its credential. The plaintext token is attached
      as `:plaintext_token` metadata on the returned record — the only place it
      is ever available.
      """

      accept [:user_id, :label, :expires_at]

      change {OpsCenter.Domain.WatchDevice.Changes.GenerateToken, []}
    end

    update :revoke do
      description "Soft-revoke: the next watch request gets a 401."
      accept []
      change set_attribute(:revoked_at, &DateTime.utc_now/0)
    end

    update :touch_last_seen do
      description "Stamped by `WatchAuth` on every authenticated watch request."
      accept []
      change set_attribute(:last_seen_at, &DateTime.utc_now/0)
    end
  end

  policies do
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

    attribute :token_hash, :binary do
      allow_nil? false
      sensitive? true
      description "SHA-256 of the `ocw_` bearer token. The token itself is never stored."
    end

    attribute :token_prefix, :string do
      allow_nil? false
      description "First characters of the token, for display/audit only."
    end

    attribute :label, :string do
      public? true
      description "Human-readable label (e.g. 'Garmin fenix 8 Pro')."
    end

    attribute :expires_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :last_seen_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :revoked_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :user, OpsCenter.Accounts.User do
      allow_nil? false
    end
  end

  identities do
    identity :unique_token_hash, [:token_hash]
  end
end

defmodule OpsCenter.Domain.PushDevice do
  @moduledoc """
  B-160: a phone (or browser) registered to receive OpsCenter notifications
  through the Expo Push API.

  One row per Expo push token. The token identifies the install, not the
  person — two accounts signing in on the same install MUST NOT share the
  row, so `register/3` refuses to upsert a token already claimed by another
  user. Re-registering your own token (fresh install token on app update,
  re-sign-in) revives the row: it clears `revoked_at` and refreshes
  `last_seen_at`.

  Dispatch lives in `OpsCenter.Agent.MobilePush`; this resource is the
  audience ledger. Users manage own devices (mirror `OpsCenter.Accounts.ApiKey`
  policies, minus the credentials plumbing), admins can manage all.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "push_devices"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :register, args: [:expo_push_token, :platform, :label, :user_id]
    define :revoke
    define :touch_last_seen
  end

  actions do
    defaults [:read, :destroy]

    create :register do
      description """
      Idempotent device registration for the idempotent client. Expects to
      run twice for the same (user, token) pair — the second run refreshes
      the row instead of erroring out.
      """

      accept [:expo_push_token, :platform, :label, :user_id]

      upsert? true
      upsert_identity :unique_push_token
      upsert_fields [:platform, :label]

      # A re-register is a client saying "this install is live again" — clear
      # the revocation and re-stamp last_seen on both the insert and the
      # conflict-update path.
      change fn changeset, _context ->
        changeset
        |> Ash.Changeset.force_change_attribute(:revoked_at, nil)
        |> Ash.Changeset.force_change_attribute(:last_seen_at, DateTime.utc_now())
      end

      # Guard the upsert against the mismatched-owner case: Ash executes the
      # conflict-update with this changeset's policies, so a token belonging
      # to another user must be rejected here before the row is touched.
      validate {__MODULE__.Validations.TokenOwner, []}
    end

    update :revoke do
      description """
      Soft-revoke: Expo reported the token dead (DeviceNotRegistered), or the
      operator removed the install server-side. The row stays for audit; the
      dispatcher filters on `is_nil(revoked_at)`.
      """

      accept []

      change set_attribute(:revoked_at, &DateTime.utc_now/0)
    end

    update :touch_last_seen do
      description """
      Stamped by the dispatcher on every push actually delivered. System
      action — no actor on the dispatch path.
      """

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

    attribute :expo_push_token, :string do
      allow_nil? false
      public? true

      description "Expo Push token (`ExponentPushToken[...]`), the stable identifier of an install."
    end

    attribute :platform, :atom do
      public? true
      description "The client platform the token belongs to."
      constraints one_of: [:ios, :android, :web]
    end

    attribute :label, :string do
      public? true
      description "Human-readable label for the device (e.g. 'Operator phone')."
    end

    attribute :last_seen_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "Last time the dispatcher actually delivered a push to this token."
    end

    attribute :revoked_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "Soft revocation: the token is dead, or the device was removed."
    end

    timestamps()
  end

  relationships do
    belongs_to :user, OpsCenter.Accounts.User do
      allow_nil? false
    end
  end

  identities do
    identity :unique_push_token, [:expo_push_token]
  end
end

defmodule OpsCenter.Domain.WatchPairing do
  @moduledoc """
  B-3014: a short-lived pairing attempt between a watch and a signed-in
  operator.

  The watch starts a pairing and displays an eight-character code. The phone
  (already authenticated as an admin) approves the code, which creates the
  `WatchDevice` and parks its plaintext token here. The watch then polls with
  the private poll token it received at start; the first successful poll
  consumes the row and clears the token.

  This resource is internal: it is never mounted on the JSON:API router and
  has no actor policies. All access goes through `OpsCenter.Watch`, which
  enforces expiry, single use and the admin gate.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table "watch_pairings"
    repo OpsCenter.Repo
  end

  code_interface do
    define :start, action: :start
    define :approve, action: :approve
    define :consume, action: :consume
  end

  actions do
    defaults [:read]

    create :start do
      accept [:code_hash, :poll_token_hash, :expires_at]
    end

    update :approve do
      accept [:user_id, :watch_device_id, :pending_token, :device_expires_at, :label]
      change set_attribute(:approved_at, &DateTime.utc_now/0)
    end

    update :consume do
      accept []
      change set_attribute(:consumed_at, &DateTime.utc_now/0)
      change set_attribute(:pending_token, nil)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :code_hash, :binary do
      allow_nil? false
      sensitive? true
    end

    attribute :poll_token_hash, :binary do
      allow_nil? false
      sensitive? true
    end

    attribute :pending_token, :string do
      allow_nil? true
      sensitive? true
      description "Plaintext watch token, present only between approval and first poll."
    end

    attribute :label, :string
    attribute :expires_at, :utc_datetime_usec, allow_nil?: false
    attribute :device_expires_at, :utc_datetime_usec, allow_nil?: true
    attribute :approved_at, :utc_datetime_usec, allow_nil?: true
    attribute :consumed_at, :utc_datetime_usec, allow_nil?: true

    timestamps()
  end

  relationships do
    belongs_to :user, OpsCenter.Accounts.User do
      allow_nil? true
    end

    belongs_to :watch_device, OpsCenter.Domain.WatchDevice do
      allow_nil? true
    end
  end

  identities do
    identity :unique_code_hash, [:code_hash]
    identity :unique_poll_token_hash, [:poll_token_hash]
  end
end

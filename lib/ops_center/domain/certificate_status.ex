defmodule OpsCenter.Domain.CertificateStatus do
  @moduledoc """
  Observed TLS certificate expiry, one upserted row per domain (B-828).

  Zero of the 57 monitoring rules covered certificate expiry before this. TLS is
  renewed by certbot on the compute hosts and distributed by
  `chat-cert-sync.service` for the XMPP VM — so there is a renewal mechanism
  and a distribution mechanism, and nothing verified either. A silent renewal
  failure is invisible until every client fails at once, at a moment nobody
  chose.

  ## Why a stored row rather than probing inside the rule

  Monitoring rules run every minute. A TLS handshake per domain per minute to
  read a value that changes once every ~60 days is waste, and it would put
  network I/O on the tick that B-447 already has to bound. `CertExpiryCheck`
  refreshes this a few times a day; the rule reads rows. Same split as
  `IndexReplicaState` -> `MeiliActivationLag`.

  ## `error` is a first-class outcome

  A domain we could not reach is NOT the same as a domain with a healthy
  certificate, and must never read as one. On failure the row keeps its previous
  `not_after` (so a transient blip does not erase what we knew) and records
  `error` + a fresh `checked_at`, letting the rule distinguish "expiring",
  "unknown for a while", and "fine".
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "certificate_status"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :record, args: [:domain]
  end

  actions do
    defaults [:read, :destroy]

    create :record do
      description "Upsert the observed certificate state for a domain."
      accept [:domain, :not_after, :issuer, :project_slug, :checked_at, :error]

      argument :domain, :string, allow_nil?: false

      upsert? true
      upsert_identity :unique_domain

      # `not_after` is deliberately NOT replaced on a failed check — a blip must
      # not erase the expiry we already knew. The worker passes the previous
      # value through when it has one.
      upsert_fields [:not_after, :issuer, :project_slug, :checked_at, :error]

      change set_attribute(:domain, arg(:domain))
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
    end

    policy action_type([:create, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :domain, :string do
      allow_nil? false
      public? true
    end

    attribute :not_after, :utc_datetime do
      public? true

      description "When the observed leaf certificate expires. Nil only if we have never successfully read one."
    end

    attribute :issuer, :string do
      public? true
      description "Issuer CN, for the alert payload. Never load-bearing."
    end

    attribute :project_slug, :string do
      public? true
    end

    attribute :checked_at, :utc_datetime do
      public? true

      description "When we last TRIED — set on failure too, so staleness of the attempt is visible separately from staleness of the cert."
    end

    attribute :error, :string do
      public? true

      description "Why the last check failed, or nil. A domain we could not reach is not a domain that is fine."
    end

    timestamps()
  end

  identities do
    identity :unique_domain, [:domain]
  end
end

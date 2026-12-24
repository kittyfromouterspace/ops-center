defmodule OpsCenter.Domain.CapabilityGrant do
  @moduledoc """
  B-1452 (SEC-01/PROD-03): a subject-bound capability grant for the
  internal API — the replacement for the shared `INTERNAL_API_TOKEN`
  bearer that every tenant VM, build worker and host currently holds.

  A grant binds ONE subject to a capability set:

  | Grant type          | Subject                                  | Capabilities (examples)            |
  |---------------------|------------------------------------------|------------------------------------|
  | `:host_observation` | one Fusebox host (`server_name`)         | host facts, security events        |
  | `:build_worker`     | one build identity (`build_agent`)       | claim/update its own build jobs    |
  | `:runtime_heartbeat`| one (project, server, placement)         | its own liveness/drain fields      |
  | `:project_domains`  | one project (`slug`)                     | its own custom domains (B-1971)    |
  | `:gate_runner`      | the gate-running project (`slug`)        | gate step timings (B-2321)         |
  | `:ssh_cert_minter`  | the agent-hosting project (`slug`)       | mint ops-agent host-SSH certs (B-1452) |
  | `:github_token_minter` | the Agents add-on's project (`slug`)  | narrow GitHub tokens from OpsCenter's App (B-54) |
  | `:dev_secrets_reader` | the Agents add-on's project (`slug`)   | one project's `dev/<slug>` secrets (B-19) |

  Only the SHA-256 hash of the bearer token is stored (`token_hash`);
  the plaintext is returned exactly once by
  `OpsCenter.ControlPlane.CapabilityGrants.issue/2` and never again —
  no listing or read action can return it because the column does not
  exist. Verification is hash lookup + status/expiry check, mirroring
  `VmBootToken` (B-042).

  Deliberately NOT modelled here: bootstrap (one-shot sealed-config
  fetch — that is `VmBootToken`, see B-1453) and operator sessions
  (User/API-key model). This resource covers the machine subjects of
  the `:internal_api` pipeline.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Domain.Changes.ValidateGrantScope

  postgres do
    table "capability_grants"
    repo OpsCenter.Repo
  end

  code_interface do
    define :create
    define :get_by_token_hash, args: [:token_hash]
    define :revoke
    define :touch_used
    define :reissue_token
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :token_hash,
        :token_sealed,
        :grant_type,
        :subject,
        :slug,
        :server_name,
        :placement_name,
        :capabilities,
        :issued_at,
        :expires_at,
        :rotation_generation
      ]

      validate ValidateGrantScope
    end

    # Seat rotation: fresh hash + fresh sealed plaintext under the SAME row
    # so the subject seat (the partial unique index) stays occupied and the
    # rotation generation advances. Used by issue_or_existing when the
    # seated grant expired or its sealed plaintext became unreadable.
    update :reissue_token do
      require_atomic? false
      accept [:token_hash, :token_sealed, :issued_at, :expires_at]

      change fn changeset, _ctx ->
        gen = Ash.Changeset.get_attribute(changeset, :rotation_generation) || 0

        changeset
        |> Ash.Changeset.change_attribute(:status, :active)
        |> Ash.Changeset.change_attribute(:revoked_at, nil)
        |> Ash.Changeset.change_attribute(:rotation_generation, gen + 1)
      end
    end

    update :revoke do
      require_atomic? false

      change fn changeset, _ctx ->
        changeset
        |> Ash.Changeset.change_attribute(:revoked_at, DateTime.utc_now())
        |> Ash.Changeset.change_attribute(:status, :revoked)
      end
    end

    update :touch_used do
      require_atomic? false
      argument :calling_ip, :string

      change fn changeset, _ctx ->
        ip = Ash.Changeset.get_argument(changeset, :calling_ip)

        changeset
        |> Ash.Changeset.change_attribute(:last_used_at, DateTime.utc_now())
        |> Ash.Changeset.change_attribute(:calling_ip, ip)
      end
    end

    read :get_by_token_hash do
      argument :token_hash, :string, allow_nil?: false
      get? true
      filter expr(token_hash == ^arg(:token_hash))
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :token_hash, :string do
      description "SHA-256 hex digest of the bearer token. The plaintext is never stored in the clear."
      allow_nil? false
      sensitive? true
    end

    attribute :token_sealed, :binary do
      description "Cloak-sealed plaintext, kept ONLY so env re-renders are idempotent (a regen must not rotate the subject's credential — that would restart the VM again). Decrypted only by CapabilityGrants.plaintext_for_grant/1 at EnvBuilder render time; no read/list action exposes it."
      sensitive? true
    end

    attribute :grant_type, :atom do
      description "Which internal-API subject class this grant authenticates."

      constraints one_of: [
                    :host_observation,
                    :build_worker,
                    :runtime_heartbeat,
                    :project_domains,
                    :gate_runner,
                    :ssh_cert_minter,
                    :github_token_minter,
                    :dev_secrets_reader
                  ]

      allow_nil? false
      public? true
    end

    attribute :subject, :string do
      description ~s(Human-readable bound identity, e.g. "fusebox/server4", "build_agent", "example_app@server6/placement:ingest".)
      allow_nil? false
      public? true
    end

    attribute :slug, :string do
      description "Project scope (runtime_heartbeat, project_domains). Machine-checkable during verification."
      public? true
    end

    attribute :server_name, :string do
      description "Host/server scope (host_observation, runtime_heartbeat)."
      public? true
    end

    attribute :placement_name, :string do
      description "Placement scope (runtime_heartbeat); nil = the default placement."
      public? true
    end

    attribute :capabilities, {:array, :atom} do
      description "Operations this subject may perform, e.g. [:heartbeat_write], [:host_facts_write, :security_events_write], [:build_claim, :artifact_write]."
      allow_nil? false
      public? true
    end

    attribute :issued_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :expires_at, :utc_datetime_usec do
      description "After this time verification rejects the grant. nil = no expiry (long-lived host/build subjects)."
      public? true
    end

    attribute :revoked_at, :utc_datetime_usec do
      description "Set when the grant is revoked; revoked grants never verify."
      public? true
    end

    attribute :status, :atom do
      description "`:active` while verification may succeed; `:revoked` once retired."
      constraints one_of: [:active, :revoked]
      default :active
      allow_nil? false
      public? true
    end

    attribute :rotation_generation, :integer do
      description "Bumped on rotation so subjects holding an older generation can be found and re-issued."
      default 0
      allow_nil? false
      public? true
    end

    attribute :last_used_at, :utc_datetime_usec do
      description "Audit: last successful verification."
      public? true
    end

    attribute :calling_ip, :string do
      description "Audit: IP of the last successful verification."
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_token_hash, [:token_hash]
  end
end

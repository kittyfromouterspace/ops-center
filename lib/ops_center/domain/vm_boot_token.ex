defmodule OpsCenter.Domain.VmBootToken do
  @moduledoc """
  One-shot bootstrap credential for a freshly-started VM.

  When the actuator is about to start a new VM at `(slug, hash)` on
  `server_name`, it resolves the project's secrets + env-vars *now*
  and stores the snapshot encrypted on this row. Fusebox writes the
  random `token` into `/run/ops/boot-token` inside the VM's rootfs
  before boot. The in-VM ops_center_runtime bootstrap reads the token,
  POSTs `/api/internal/secrets/bundle`, and receives the snapshot.

  The snapshot is frozen at issue time — a Secret edit between issue
  and fetch does NOT leak into the in-flight boot. That race lands on
  the next VM restart instead.

  Idempotent fetch: a second call with the same token returns the
  same bundle (handles transport retries; also lets an operator flip
  `force_reissue` to allow a no-rebuild restart).
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "vm_boot_tokens"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get_by_token_hash, args: [:token_hash]
    define :active_for_replica, args: [:slug, :artifact_hash]
    define :refresh_candidates
    define :create
    define :mark_consumed
    define :refresh
    define :reseal
    define :delivery_tokens_for_replica, args: [:slug, :artifact_hash, :server_name]
    define :enable
    define :disable
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :project_id,
        :slug,
        :artifact_hash,
        :server_name,
        :vm_name,
        :token_hash,
        :token,
        :sealed_bundle,
        :issued_at,
        :expires_at
      ]
    end

    update :mark_consumed do
      require_atomic? false
      argument :calling_ip, :string

      change fn changeset, _ctx ->
        ip = Ash.Changeset.get_argument(changeset, :calling_ip)

        changeset
        |> Ash.Changeset.change_attribute(:consumed_at, DateTime.utc_now())
        |> Ash.Changeset.change_attribute(:calling_ip, ip)
      end
    end

    # B-069: rotate an *unconsumed* boot token in place — fresh random
    # token_hash + fresh TTL — so a VM whose first bootstrap hasn't
    # succeeded yet (e.g. OpsCenter front door was down) keeps a live
    # token across heart-driven restarts. Keeps sealed_bundle and leaves
    # consumed_at nil. Caller (`Secrets.refresh_boot_token`) only invokes
    # this on active, never-consumed rows; the new token must be re-pushed
    # to the running VM. The short TTL is preserved, so a leaked *old*
    # token still dies on its original schedule.
    update :refresh do
      require_atomic? false
      # B-091: re-seal sealed_bundle alongside the rotation so binding
      # changes made after issue reach the still-unbootstrapped VM. The
      # refresher re-pushes the new token, so rotating its hash is safe here.
      accept [:token_hash, :issued_at, :expires_at, :sealed_bundle]
    end

    # B-091: re-seal ONLY the bundle of a token a running VM already holds.
    # token_hash is deliberately untouched — the VM still has that plaintext
    # on /run/ops/boot-token, and its idempotent re-fetch (on the next
    # in-place restart) must keep resolving to this row. Driven from the
    # reconciler's apply_config path so a `:bundle` Secret/binding change
    # converges to the running VM without a full version swap.
    update :reseal do
      require_atomic? false
      accept [:sealed_bundle]
    end

    update :enable do
      require_atomic? false
      change set_attribute(:status, :active)
    end

    update :disable do
      require_atomic? false
      change set_attribute(:status, :disabled)
    end

    read :get_by_token_hash do
      argument :token_hash, :string, allow_nil?: false
      get? true
      filter expr(token_hash == ^arg(:token_hash))
    end

    read :active_for_replica do
      description "Active tokens issued for a given (slug, artifact_hash). Used by the heartbeat-driven auto-disable to find tokens to retire once all replicas converge."
      argument :slug, :string, allow_nil?: false
      argument :artifact_hash, :string, allow_nil?: false

      filter expr(
               slug == ^arg(:slug) and artifact_hash == ^arg(:artifact_hash) and
                 status == :active
             )
    end

    read :refresh_candidates do
      description "B-069: active, never-consumed tokens — candidates the BootTokenRefresher re-pushes to still-running VMs that haven't bootstrapped yet."
      filter expr(status == :active and is_nil(consumed_at))
    end

    read :delivery_tokens_for_replica do
      description "B-091: the consumed token(s) a running VM re-fetches on every restart (any status — it stays the delivery vehicle after TokenLifecycle disables it). Re-sealed on config convergence so :bundle binding changes reach the VM."
      argument :slug, :string, allow_nil?: false
      argument :artifact_hash, :string, allow_nil?: false
      argument :server_name, :string, allow_nil?: false

      filter expr(
               slug == ^arg(:slug) and artifact_hash == ^arg(:artifact_hash) and
                 server_name == ^arg(:server_name) and not is_nil(consumed_at)
             )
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

    attribute :project_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :slug, :string do
      allow_nil? false
      public? true
    end

    attribute :artifact_hash, :string do
      description "sha256 of the artifact this token was issued for."
      allow_nil? false
      public? true
    end

    attribute :server_name, :string do
      allow_nil? false
      public? true
    end

    attribute :vm_name, :string do
      description "Firecracker instance name the token was issued to."
      allow_nil? false
      public? true
    end

    attribute :token, :string do
      description "Plaintext bearer token. Deprecated — new tokens use token_hash only (B-042). Kept for migration backfill; set to nil for new tokens."
      sensitive? true
    end

    attribute :token_hash, :string do
      description "SHA-256 hex digest of the bearer token. Used for lookup. The plaintext token is never stored."
      allow_nil? false
      sensitive? true
    end

    attribute :sealed_bundle, :binary do
      description "Cloak-encrypted JSON map of env_var_name => value."
      allow_nil? false
      sensitive? true
    end

    attribute :issued_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :expires_at, :utc_datetime_usec do
      description "After this time, an unconsumed token is rejected."
      allow_nil? false
      public? true
    end

    attribute :consumed_at, :utc_datetime_usec do
      description "Set on first successful fetch. Subsequent fetches are idempotent."
      public? true
    end

    attribute :status, :atom do
      description "`:active` while reads are allowed; `:disabled` once a higher layer (heartbeat-driven auto-disable, operator override) has retired the token."
      constraints one_of: [:active, :disabled]
      default :active
      allow_nil? false
      public? true
    end

    attribute :calling_ip, :string do
      description "Audit: IP of the first successful fetch."
      public? true
    end

    timestamps()
  end

  identities do
    # B-042: uniqueness is on the hash, not the plaintext token.
    # Plaintext tokens are never stored for new rows.
    identity :unique_token_hash, [:token_hash]
  end
end

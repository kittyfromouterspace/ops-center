defmodule OpsCenter.Domain.Secret do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.ControlPlane.Changes.SyncIntentAfterSecret
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Insight.Changes.EmitChange
  alias OpsCenter.Runtime.SshKey

  postgres do
    table "secrets"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list_secrets, action: :read
    define :get_by_service_and_key, args: [:service, :key]
    define :set_secret, args: [:service, :key, :value, :description]
    define :delete_secret, action: :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:service, :key, :encrypted_value, :description, :is_active, :rotatable]

      change SyncIntentAfterSecret
      # B-2479: record the write (names only) on the insight timeline.
      change {EmitChange, kind: :secret}
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:encrypted_value, :description, :is_active, :rotatable]

      change SyncIntentAfterSecret
      # B-2479: record the write (names only) on the insight timeline.
      change {EmitChange, kind: :secret}
    end

    read :get_by_service_and_key do
      argument :service, :string, allow_nil?: false
      argument :key, :string, allow_nil?: false
      get? true

      filter expr(service == ^arg(:service) and key == ^arg(:key))
    end

    action :set_secret do
      argument :service, :string, allow_nil?: false
      argument :key, :string, allow_nil?: false
      argument :value, :string, allow_nil?: false, sensitive?: true
      argument :description, :string

      run fn input, _context ->
        # B-5143: a private key pasted through a single-line field (or with
        # CRLF) is stored in the form OpenSSH reads; other values as given.
        value = input.arguments.value
        value = if SshKey.private_key?(value), do: SshKey.normalize(value), else: value
        encrypted = OpsCenter.Vault.encrypt!(value)

        result =
          case Secret.get_by_service_and_key(
                 input.arguments.service,
                 input.arguments.key,
                 authorize?: false,
                 not_found_error?: false
               ) do
            {:ok, nil} ->
              attrs = %{
                service: input.arguments.service,
                key: input.arguments.key,
                encrypted_value: encrypted,
                description: input.arguments.description
              }

              Secret
              |> Ash.Changeset.for_create(:create, attrs)
              |> Ash.create(authorize?: false)

            {:ok, existing} ->
              attrs = %{encrypted_value: encrypted}

              attrs =
                if input.arguments[:description],
                  do: Map.put(attrs, :description, input.arguments.description),
                  else: attrs

              existing
              |> Ash.Changeset.for_update(:update, attrs)
              |> Ash.update(authorize?: false)

            {:error, error} ->
              {:error, error}
          end

        case result do
          {:ok, _record} -> :ok
          {:error, error} -> {:error, error}
        end
      end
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

    policy action(:set_secret) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :service, :string do
      allow_nil? false
      public? true
    end

    attribute :key, :string do
      allow_nil? false
      public? true
    end

    attribute :encrypted_value, :binary do
      allow_nil? false
      sensitive? true
    end

    attribute :description, :string do
      public? true
    end

    attribute :is_active, :boolean do
      default true
      allow_nil? false
      public? true
    end

    # B-3233: some Tier-2 bindings are plain config (hostnames, URLs, paths,
    # booleans) stored sealed for historical reasons. They are NOT credentials
    # and must not be reported as rotation debt. Declared data, not a name
    # blacklist: the wrong env var is still a credential and still rotates.
    attribute :rotatable, :boolean do
      default true
      allow_nil? false
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_service_key, [:service, :key]
  end
end

defmodule OpsCenter.Domain.ContainerBinding do
  @moduledoc """
  Maps secrets to project container environment variables.

  Each binding declares: "For project X, inject the secret at
  service/key as the environment variable Y." Resolution happens at
  container creation time through `ContainerSecretResolver`.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.ControlPlane.Changes.SetProjectIdFromSlug
  alias OpsCenter.ControlPlane.Changes.SyncIntentAfterBinding
  alias OpsCenter.Insight.Changes.EmitChange

  postgres do
    table "container_bindings"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list_all, action: :read
    define :list_for_project, args: [:project_slug]
    define :create_binding, action: :create
    define :update_binding, action: :update
    define :delete_binding, action: :destroy
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :project_slug,
        :project_id,
        :env_var_name,
        :secret_service,
        :secret_key,
        :description,
        :is_active,
        :via
      ]

      # Resolve project_id from project_slug BEFORE the sync after_action,
      # so a binding created by slug (the operator LiveView path) still
      # moves desired_config_hash. See SetProjectIdFromSlug (B-074).
      change SetProjectIdFromSlug
      change SyncIntentAfterBinding
      # B-2479: record the write (names only) on the insight timeline.
      change {EmitChange, kind: :binding}
      validate __MODULE__.ValidateViaNotBootCritical
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:env_var_name, :secret_service, :secret_key, :description, :is_active, :via]

      change SetProjectIdFromSlug
      change SyncIntentAfterBinding
      # B-2479: record the write (names only) on the insight timeline.
      change {EmitChange, kind: :binding}
      validate __MODULE__.ValidateViaNotBootCritical
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      change SyncIntentAfterBinding
      # B-2479: record the write (names only) on the insight timeline.
      change {EmitChange, kind: :binding}
    end

    read :list_for_project do
      argument :project_slug, :string, allow_nil?: false
      filter expr(project_slug == ^arg(:project_slug) and is_active == true)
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
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    # B-5043: what the control plane itself is configured with is admin-only.
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if expr(not exists(project, system == true))
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  # B-5396: the name is written into the env file a VM boots from. Hyphens
  # are allowed because OpsCenter's own names carry a mission's slug
  # (DEPLOY_KEY_<SLUG>, AGENT_DEPLOY_KEY_<SLUG>).
  validations do
    validate match(:env_var_name, ~r/\A[A-Za-z_][A-Za-z0-9_-]*\z/),
      on: [:create, :update],
      where: [changing(:env_var_name)],
      message: "must contain only letters, digits, underscores and hyphens, and start with a letter or an underscore"
  end

  attributes do
    uuid_primary_key :id

    attribute :project_slug, :string do
      allow_nil? false
      public? true
    end

    attribute :env_var_name, :string do
      allow_nil? false
      public? true
    end

    attribute :secret_service, :string do
      allow_nil? false
      public? true
    end

    attribute :secret_key, :string do
      allow_nil? false
      public? true
    end

    attribute :description, :string do
      public? true
    end

    attribute :is_active, :boolean do
      default true
      allow_nil? false
      public? true
    end

    attribute :via, :atom do
      allow_nil? false
      default :env_file
      constraints one_of: [:env_file, :bundle]
      public? true

      description "Delivery path for the resolved secret: :env_file (on-disk) or :bundle (OpsCenter.Runtime persistent_term, never touches disk)"
    end

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      attribute_writable? true
      allow_nil? true
    end
  end

  identities do
    identity :unique_project_env_var, [:project_slug, :env_var_name]
  end

  # Keys that must remain in the env file because the VM needs them before
  # ops_center_runtime fetches the bundle (BEAM distribution, OpsCenter URL discovery).
  #
  # RELEASE_COOKIE is intentionally NOT here: although the cookie is needed
  # before the node clusters, `OpsCenter.Runtime.Secrets` now applies it via
  # `:erlang.set_cookie/1` during `bootstrap!/0` — which runs before
  # `Cluster.Connector` opens any connection — so the cookie can travel in the
  # sealed bundle (`via: :bundle`) and never touch disk. The remaining keys
  # are consumed at VM start (node name / distribution mode) or are required
  # to FETCH the bundle (OPS_CENTER_URL), so they cannot themselves be bundled.
  defmodule ValidateViaNotBootCritical do
    @moduledoc false
    use Ash.Resource.Validation

    @boot_critical ~w(
      OPS_CENTER_URL VM_CALLBACK_URL RELEASE_DISTRIBUTION
      RELEASE_NODE SERVER_NAME ARTIFACT_HASH CONFIG_HASH
    )

    @impl true
    def validate(changeset, _opts, _context) do
      env_var = Ash.Changeset.get_attribute(changeset, :env_var_name)
      via = Ash.Changeset.get_attribute(changeset, :via)

      if via == :bundle and env_var in @boot_critical do
        {:error, field: :via, message: "#{env_var} is boot-critical and must use via: :env_file"}
      else
        :ok
      end
    end
  end
end

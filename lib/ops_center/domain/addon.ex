defmodule OpsCenter.Domain.Addon do
  @moduledoc """
  A registered add-on (B-5059): a separate service served under a path on
  ops center's edge, which describes itself with a manifest at
  `<base_url>/api/addon/manifest` (see `OpsCenter.Addons`).

  The bearer core presents to the add-on lives in the secret store
  (service `addons`, key `credential_key`); this record only names it.
  Admin-only throughout.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "addons"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list_addons, action: :read
    define :get_by_slug, action: :read, get_by: [:slug]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:slug, :name, :base_url, :credential_key, :enabled, :edge_project]
    end

    update :update do
      primary? true
      # The format validations below are not atomic-capable.
      require_atomic? false
      accept [:name, :base_url, :enabled, :edge_project]
    end
  end

  policies do
    policy always() do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  validations do
    validate match(:slug, ~r/^[a-z][a-z0-9_-]{0,39}$/),
      message: "must be lowercase letters, digits, - or _, starting with a letter"

    validate match(:base_url, ~r{^https?://[^\s/]+}), message: "must be an http(s) URL"

    validate match(:edge_project, ~r/^[a-z][a-z0-9_-]{0,62}$/),
      message: "must be a project slug",
      where: present(:edge_project)
  end

  attributes do
    uuid_primary_key :id

    attribute :slug, :string, allow_nil?: false, public?: true
    attribute :name, :string, allow_nil?: false, public?: true
    attribute :base_url, :string, allow_nil?: false, public?: true

    attribute :credential_key, :string do
      allow_nil? true
      public? true
      description "Key of the Secret (service \"addons\") holding the bearer core presents."
    end

    attribute :enabled, :boolean, allow_nil?: false, default: true, public?: true

    attribute :edge_project, :string do
      allow_nil? true
      public? true

      description "B-5061: the project whose edge backend (be_<slug>) serves the add-on's mount path on core's host."
    end

    timestamps()
  end

  identities do
    identity :unique_slug, [:slug]
  end
end

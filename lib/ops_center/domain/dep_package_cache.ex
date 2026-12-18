defmodule OpsCenter.Domain.DepPackageCache do
  @moduledoc """
  B-058: per-package freshness ledger for dependency monitoring.

  One row per (name, ecosystem) pair. `last_checked_at IS NULL` or older
  than 24 hours means stale — `DepPackageChecker` will re-fetch from hex.pm.

  Single writer: `OpsCenter.Jobs.DepPackageChecker`.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "dep_package_cache"
    repo OpsCenter.Repo
  end

  code_interface do
    define :register_bulk
    define :mark_checked
    define :list_stale
  end

  actions do
    defaults [:read]

    create :register_bulk do
      description "Bulk-insert new packages; skip rows that already exist."
      accept [:name, :ecosystem]

      upsert? true
      upsert_identity :unique_name_ecosystem
      upsert_fields []
    end

    update :mark_checked do
      accept [:latest_version, :hex_url, :advisories_url, :not_on_hex, :last_checked_at]
    end

    read :list_stale do
      description "Packages whose last_checked_at is NULL or older than 24h."
      filter expr(is_nil(last_checked_at) or last_checked_at < ago(24, :hour))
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

    policy action_type([:create, :update]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      description "Hex package name, e.g. \"ash\"."
      allow_nil? false
      public? true
    end

    attribute :ecosystem, :atom do
      description "Package ecosystem: :elixir, :javascript or :alpine (guest OS)."
      allow_nil? false
      public? true
      # B-1071: `:alpine` added for guest OS packages. The applications run on
      # Alpine images whose apk contents nothing was checking — 92 packages per
      # VM, including per-project extras declared in each repo's `packages` file
      # (imagemagick, poppler-utils, rsync on example_app) which are installed into
      # the rootfs and so show up in `apk info -v` alongside the base.
      constraints one_of: [:elixir, :javascript, :alpine]
    end

    attribute :latest_version, :string do
      description "Latest version from hex.pm / npm."
      public? true
    end

    attribute :hex_url, :string do
      description "https://hex.pm/packages/:name"
      public? true
    end

    attribute :advisories_url, :string do
      description "https://hex.pm/packages/:name/advisories"
      public? true
    end

    attribute :not_on_hex, :boolean do
      description "True if the package was not found on hex.pm (private dep)."
      allow_nil? false
      default false
      public? true
    end

    attribute :last_checked_at, :utc_datetime_usec do
      description "Last successful fetch from hex.pm. nil = never checked."
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_name_ecosystem, [:name, :ecosystem]
  end
end

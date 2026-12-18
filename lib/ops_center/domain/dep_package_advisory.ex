defmodule OpsCenter.Domain.DepPackageAdvisory do
  @moduledoc """
  B-058: security advisory for a specific dep version.

  One row per (package_name, ecosystem, version, ghsa_id). Advisory rows are
  kept even after withdrawal so the audit log remains intact — `withdrawn_at`
  marks retracted advisories.

  Single writer: `OpsCenter.Jobs.DepPackageChecker`.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "dep_package_advisories"
    repo OpsCenter.Repo
  end

  code_interface do
    define :upsert
    define :list_active
  end

  actions do
    defaults [:read]

    # B-1071: `:withdrawn_at` is accepted here now. The attribute existed and
    # `fire_advisory_alert/1` already skipped withdrawn advisories — but this
    # action would not accept it, so it could never be set and that skip could
    # never fire. There is a `mark_withdrawn` update action, but nothing calls
    # it; OSV reports withdrawal inline on the advisory, so the upsert is where
    # it belongs.
    #
    # Found the loud way: the first full OSV pass located real advisories and
    # then failed EVERY upsert with `NoSuchInput: :withdrawn_at` — which reads
    # downstream as "0 advisories", a clean bill of health produced by a write
    # error.
    create :upsert do
      accept [
        :package_name,
        :ecosystem,
        :version,
        :ghsa_id,
        :cve_aliases,
        :summary,
        :cvss_score,
        :cvss_rating,
        :affected_range,
        :html_url,
        :published_at,
        :withdrawn_at,
        :last_seen_at
      ]

      upsert? true
      upsert_identity :unique_advisory

      upsert_fields [
        :cve_aliases,
        :summary,
        :cvss_score,
        :cvss_rating,
        :affected_range,
        :html_url,
        :published_at,
        # Withdrawal happens AFTER we first record an advisory, so it must be an
        # upsert field too, or a retracted advisory would keep alerting.
        :withdrawn_at,
        :last_seen_at
      ]
    end

    update :mark_withdrawn do
      accept [:withdrawn_at]
    end

    read :list_active do
      description "All active (non-withdrawn) advisories."
      filter expr(is_nil(withdrawn_at))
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

    attribute :package_name, :string, allow_nil?: false, public?: true

    attribute :ecosystem, :atom do
      allow_nil? false
      public? true
      # B-1071: `:alpine` added for guest OS packages. The applications run on
      # Alpine images whose apk contents nothing was checking — 92 packages per
      # VM, including per-project extras declared in each repo's `packages` file
      # (imagemagick, poppler-utils, rsync on example_app) which are installed into
      # the rootfs and so show up in `apk info -v` alongside the base.
      constraints one_of: [:elixir, :javascript, :alpine]
    end

    attribute :version, :string, allow_nil?: false, public?: true

    attribute :ghsa_id, :string do
      description "e.g. GHSA-rhv4-8758-jx7v"
      allow_nil? false
      public? true
    end

    attribute :cve_aliases, {:array, :string} do
      allow_nil? false
      default []
      public? true
    end

    attribute :summary, :string, public?: true
    attribute :cvss_score, :float, public?: true
    attribute :cvss_rating, :string, public?: true
    attribute :affected_range, :string, public?: true
    attribute :html_url, :string, public?: true
    attribute :published_at, :utc_datetime_usec, public?: true
    attribute :withdrawn_at, :utc_datetime_usec, public?: true

    attribute :last_seen_at, :utc_datetime_usec do
      description "Updated on each check that still returns this advisory."
      allow_nil? false
      public? true
    end

    timestamps()
  end

  identities do
    identity :unique_advisory, [:package_name, :ecosystem, :version, :ghsa_id]
  end
end

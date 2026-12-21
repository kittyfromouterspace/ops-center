defmodule OpsCenter.Accounts.OauthClient do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "oauth_clients"
    repo OpsCenter.Repo
  end

  actions do
    defaults [:read, :destroy]

    create :register do
      accept [
        :client_name,
        :redirect_uris,
        :grant_types,
        :response_types,
        :token_endpoint_auth_method,
        :scope,
        :skip_consent
      ]
    end

    create :register_cimd do
      upsert? true
      upsert_identity :by_cimd_url

      accept [
        :cimd_url,
        :client_name,
        :redirect_uris,
        :grant_types,
        :response_types,
        :token_endpoint_auth_method,
        :scope
      ]
    end

    update :touch do
      accept []
      change atomic_update(:last_used_at, expr(now()))
    end

    # Static-registration maintenance (mix ops_center.oauth.register_client):
    # re-running registration for an existing client refreshes its redirect
    # URIs in place.
    update :update_redirects do
      accept [:redirect_uris]
    end

    # B-5092: static registration only (config or the mix task) marks a
    # first-party client whose consent screen is skipped. CIMD clients
    # never get it.
    update :set_skip_consent do
      accept [:skip_consent]
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :client_name, :string do
      allow_nil? false
      public? true
    end

    attribute :redirect_uris, {:array, :string} do
      allow_nil? false
      public? true
    end

    attribute :grant_types, {:array, :string} do
      public? true
    end

    attribute :response_types, {:array, :string} do
      public? true
    end

    attribute :token_endpoint_auth_method, :string do
      public? true
    end

    attribute :scope, :string do
      public? true
    end

    # B-5092: a first-party client (an add-on mounted under ops center's own
    # origin) for which OpsCenterWeb.Plugs.FirstPartyConsent records the
    # consent instead of showing the screen. Set by static registration only.
    attribute :skip_consent, :boolean do
      allow_nil? false
      default false
      public? true
    end

    attribute :cimd_url, :string do
      public? true
    end

    attribute :last_used_at, :utc_datetime_usec do
      public? true
    end

    timestamps()
  end

  identities do
    identity :by_cimd_url, [:cimd_url]
  end
end

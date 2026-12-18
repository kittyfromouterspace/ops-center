defmodule OpsCenter.Oauth2Server do
  @moduledoc """
  OAuth 2.1 authorization-server configuration.

  See `AshAuthentication.Oauth2Server` for all options.
  """

  use AshAuthentication.Oauth2Server,
    otp_app: :ops_center,
    user_resource: OpsCenter.Accounts.User,
    issuer_url: {OpsCenter.Secrets, []},
    resource_url: {OpsCenter.Secrets, []},
    signing_secret: {OpsCenter.Secrets, []},
    client_resource: OpsCenter.Accounts.OauthClient,
    authorization_code_resource: OpsCenter.Accounts.OauthAuthorizationCode,
    refresh_token_resource: OpsCenter.Accounts.OauthRefreshToken,
    consent_resource: OpsCenter.Accounts.OauthConsent,
    # "api" = call /api/v1 as the consenting user. An "mcp" scope for the /mcp
    # endpoint is a deliberate follow-up (B-1267), not part of the dashboard
    # SSO rollout.
    scopes: ["api"],
    # Static registration only (project Decision 9): the fleet is a closed set
    # of first-party tools, so RFC 7591 DCR and CIMD stay off — clients are
    # registered out-of-band (mix ops.oauth.register_client, B-1266).
    dcr_enabled?: false,
    cimd_enabled?: false,
    sign_in_path: "/sign-in"
end

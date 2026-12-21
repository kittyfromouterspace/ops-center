defmodule OpsCenterWeb.Plugs.FirstPartyConsent do
  @moduledoc """
  B-5092: no consent screen for a first-party OAuth client.

  An add-on mounted under ops center's own origin (Agents at `/agents`)
  signs its users in through ops center's OAuth server. Asking each of them
  to consent to a part of ops center itself is friction with no meaning, so
  a client registered with `skip_consent` (static registration only: the
  `OPSCENTER_OAUTH_STATIC_CLIENTS` config or the mix task) has its consent
  recorded here, just before the library's consent step. The library then
  finds prior consent and redirects with a code, exactly as on a second
  visit.

  Consent is recorded only for a `GET` of the authorize endpoint with a
  signed-in user (after the browser pipeline's TOTP check) and a request
  the library itself accepts: known client, registered redirect URI, PKCE,
  and a scope the server offers. Anything else passes through untouched,
  so errors, the sign-in redirect and every other client's consent screen
  behave as before.
  """

  @behaviour Plug

  import Plug.Conn

  alias AshAuthentication.Oauth2Server.Authorize

  require Logger

  @impl Plug
  def init(opts) do
    %{
      server: Keyword.fetch!(opts, :oauth2_server),
      path: Keyword.get(opts, :path, "/oauth/authorize")
    }
  end

  @impl Plug
  def call(%Plug.Conn{method: "GET", request_path: path} = conn, %{path: path} = opts) do
    with %{} = user <- Ash.PlugHelpers.get_actor(conn),
         conn = fetch_query_params(conn),
         tenant_opts = tenant_opts(conn),
         {:ok, %{client: %{skip_consent: true} = client} = validated} <-
           Authorize.validate_request(opts.server, conn.query_params, tenant_opts),
         false <- Authorize.consented?(opts.server, user, client, validated.scope, tenant_opts) do
      Authorize.grant_consent!(opts.server, user, client, validated.scope, tenant_opts)

      Logger.info("oauth: consent recorded for first-party client #{client.client_name} (user #{user.id})")

      conn
    else
      _ -> conn
    end
  end

  def call(conn, _opts), do: conn

  defp tenant_opts(conn) do
    case Ash.PlugHelpers.get_tenant(conn) do
      nil -> []
      tenant -> [tenant: tenant]
    end
  end
end

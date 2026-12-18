defmodule Mix.Tasks.OpsCenter.Oauth.RegisterClient do
  @shortdoc "Register a static OAuth 2.1 client (B-1266) and print its client_id."

  @moduledoc """
  Registers a first-party OAuth client for the authorization server
  (B-1265). Registration is static by decision — DCR and CIMD are off — so
  every fleet tool gets its client row here.

      mix ops_center.oauth.register_client coding_agent \
        --redirect-uri https://forge.example.org/auth/ops_center/callback \
        --redirect-uri http://localhost:4000/auth/ops_center/callback

  Clients are public (PKCE-only, `token_endpoint_auth_method: "none"` — the
  library's v0.3 supports no confidential clients), so there is NO client
  secret to provision: the printed `client_id` is a non-secret UUID the
  tool puts in its own config (for example via `OPSCENTER_OAUTH_CLIENT_ID`).

  Re-running for the same client name updates the redirect URIs in place.
  """

  use Mix.Task

  alias OpsCenter.Accounts.OauthClient

  require Ash.Query

  @impl Mix.Task
  def run(argv) do
    {opts, args, _} =
      OptionParser.parse(argv,
        strict: [redirect_uri: :keep, scope: :string],
        aliases: [r: :redirect_uri]
      )

    Mix.Task.run("app.start")

    redirect_uris = Keyword.get_values(opts, :redirect_uri)
    scope = Keyword.get(opts, :scope, "api")

    with [name] <- args,
         true <- redirect_uris != [] do
      register(name, redirect_uris, scope)
    else
      _ ->
        Mix.shell().error("""
        usage: mix ops_center.oauth.register_client <name> \\
               --redirect-uri <uri> [--redirect-uri <uri>...] [--scope "api"]
        """)

        exit({:shutdown, 1})
    end
  end

  defp register(name, redirect_uris, scope) do
    attrs = %{
      client_name: name,
      redirect_uris: redirect_uris,
      grant_types: ["authorization_code", "refresh_token"],
      response_types: ["code"],
      token_endpoint_auth_method: "none",
      scope: scope
    }

    client =
      case OauthClient
           |> Ash.Query.filter(client_name: name)
           |> Ash.read_one(authorize?: false) do
        {:ok, nil} ->
          OauthClient
          |> Ash.Changeset.for_create(:register, attrs)
          |> Ash.create!(authorize?: false)

        {:ok, existing} ->
          existing
          |> Ash.Changeset.for_update(:update_redirects, %{redirect_uris: redirect_uris})
          |> Ash.update!(authorize?: false)
      end

    Mix.shell().info("""

    OAuth client registered:

      client_id:   #{client.id}
      name:        #{client.client_name}
      redirects:   #{Enum.join(client.redirect_uris, ", ")}
      scope:       #{client.scope}
      auth method: #{client.token_endpoint_auth_method} (public client, PKCE — no secret)

    Wire the client_id into the tool's config (non-secret). For example:
    OPSCENTER_OAUTH_CLIENT_ID=#{client.id}
    """)
  end
end

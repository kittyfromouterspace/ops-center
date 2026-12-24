defmodule OpsCenterWeb.GitHubOAuthController do
  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubClient

  require Logger

  @state_max_age_seconds 600

  @doc """
  B-1458 (SEC-06): the outbound leg of the OAuth flow. Generates a one-time
  state, binds it to the admin's session, and redirects to GitHub with it.
  SettingsLive links here instead of embedding a pre-built authorize URL whose
  state was generated and then thrown away.
  """
  def start(conn, _params) do
    user = conn.assigns[:current_user]

    cond do
      is_nil(user) or user.platform_role != :admin ->
        conn
        |> put_flash(:error, "GitHub connection requires an authenticated admin.")
        |> redirect(to: "/sign-in")

      not GitHubClient.configured?() ->
        conn
        |> put_flash(:error, "GitHub OAuth is not configured.")
        |> redirect(to: "/settings")

      true ->
        state = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

        conn
        |> put_session(:github_oauth_state, %{
          value: state,
          at: System.system_time(:second)
        })
        |> redirect(external: authorize_url!(state))
    end
  end

  def callback(conn, %{"code" => code} = params) do
    user = conn.assigns[:current_user]
    state = Map.get(params, "state")

    cond do
      is_nil(user) or user.platform_role != :admin ->
        conn
        |> put_flash(:error, "GitHub connection requires an authenticated admin.")
        |> redirect(to: "/sign-in")

      not state_valid?(conn, state) ->
        Logger.warning(
          "GitHubOAuth: state validation failed (missing, expired, mismatched or replayed) user_id=#{user.id}"
        )

        conn
        |> delete_session(:github_oauth_state)
        |> put_flash(:error, "GitHub OAuth state mismatch — start the connection again.")
        |> redirect(to: "/settings")

      true ->
        # One-time consume: a replayed state no longer matches.
        conn
        |> delete_session(:github_oauth_state)
        |> handle_callback(code)
    end
  end

  def callback(conn, _params) do
    conn
    |> put_flash(:error, "GitHub OAuth callback missing code parameter")
    |> redirect(to: "/settings")
  end

  defp state_valid?(conn, state) when is_binary(state) do
    case get_session(conn, :github_oauth_state) do
      %{value: stored, at: at} when is_binary(stored) and is_integer(at) ->
        fresh? = System.system_time(:second) - at <= @state_max_age_seconds

        # Constant-time compare: the state is the CSRF token for this flow.
        fresh? && Plug.Crypto.secure_compare(stored, state)

      _ ->
        false
    end
  end

  defp state_valid?(_conn, _state), do: false

  defp authorize_url!(state) do
    host =
      Application.get_env(:ops_center, OpsCenterWeb.Endpoint)[:url][:host] ||
        OpsCenter.Site.public_host()

    {:ok, url} = GitHubClient.authorize_url("https://#{host}/auth/github/callback", state)
    url
  end

  defp handle_callback(conn, code) do
    case GitHubClient.exchange_code_for_token(code) do
      {:ok, token, _scope} ->
        # Store the token encrypted in our secret engine
        # authz: admin-only (checked above); integration secret has no project owner
        Secret.set_secret("github", "access_token", token, "GitHub OAuth access token", authorize?: false)

        # B-5293: a fresh token; forget the last check and any cached token
        OpsCenter.Infrastructure.GitHubToken.reset_cache()

        # Fetch and store the username
        case GitHubClient.get_user(token) do
          {:ok, %{"login" => username}} ->
            # authz: admin-only (checked above); integration secret has no project owner
            Secret.set_secret("github", "username", username, "GitHub connected account", authorize?: false)

            Logger.info("GitHub OAuth connected as #{username}")

            conn
            |> put_flash(:info, "GitHub connected as #{username}")
            |> redirect(to: "/settings")

          _ ->
            conn
            |> put_flash(:info, "GitHub connected (could not fetch username)")
            |> redirect(to: "/settings")
        end

      {:error, reason} ->
        Logger.error("GitHub OAuth failed: #{inspect(reason)}")

        conn
        |> put_flash(:error, "GitHub connection failed: #{inspect(reason)}")
        |> redirect(to: "/settings")
    end
  end
end

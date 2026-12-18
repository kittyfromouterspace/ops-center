defmodule OpsCenterWeb.ApiAuth do
  @moduledoc """
  B-3023: the single source of truth for resolving an API bearer token to a
  user. Both the router's `:api` pipeline and the `/api/socket` connect path
  run `call/2` below, so the two accept *exactly* the same credentials and
  cannot drift apart.

  Accepted credential classes (identical to the pre-B-3023 `:api` pipeline):

    * an AshAuthentication session JWT (`load_from_bearer` + `set_actor`);
    * an OAuth 2.1 access token minted by `OpsCenter.Oauth2Server`
      (`BearerPlug`, which sets the actor);
    * a personal API key (`AshAuthentication.Strategy.ApiKey.Plug`).

  Watch credentials (`ocw_`) are a separate class handled by
  `OpsCenterWeb.Plugs.WatchAuth` / `OpsCenter.Watch`; none of the steps below
  recognise them, so they can never authenticate here.

  The active-account gate (B-1458 / SEC-07) is the same `RequireApiAuth` plug
  the router uses for `:api` and `:mcp` — it is invoked at the end of `call/2`
  rather than reimplemented.
  """
  @behaviour Plug

  import Plug.Conn

  alias AshAuthentication.Phoenix.Oauth2Server.BearerPlug
  alias AshAuthentication.Plug.Helpers
  alias OpsCenter.Accounts.User
  alias OpsCenter.Oauth2Server
  alias OpsCenterWeb.Plugs.RequireApiAuth

  @api_key_plug_opts AshAuthentication.Strategy.ApiKey.Plug.init(
                       resource: User,
                       required?: false
                     )

  @oauth_bearer_plug_opts BearerPlug.init(
                            oauth2_server: Oauth2Server,
                            required?: false
                          )

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn =
      conn
      |> load_session_jwt()
      |> set_actor_from_session()
      |> load_oauth_access_token()
      |> load_api_key()

    # ApiKey.Plug 401s + halts on an unrecognised Bearer token. The real
    # pipeline stops there too; don't run the active-account gate (or try to
    # send a second response) on an already-sent conn — the socket caller
    # builds a throwaway conn and cannot tolerate Plug.Conn.AlreadySentError.
    if conn.halted, do: conn, else: RequireApiAuth.call(conn, [])
  end

  @doc """
  Resolve a raw bearer token to an active user, or `:error`.

  This deliberately runs the *same* `call/2` plug chain as the `:api`
  pipeline on a throwaway conn: there is no second token-verification code
  path that could accept a credential the HTTP API would reject (or vice
  versa). The socket passes its `token` connect param here.
  """
  def authenticate_token(token) when is_binary(token) and token != "" do
    conn =
      :get
      |> Plug.Test.conn("/")
      |> put_req_header("authorization", "Bearer #{token}")
      |> call([])

    if conn.halted do
      :error
    else
      case conn.assigns[:current_user] do
        %User{} = user -> {:ok, user}
        _ -> :error
      end
    end
  end

  def authenticate_token(_token), do: :error

  # The three resolution steps, in the same order as the original router
  # pipeline. The comments in router.ex explaining the ordering still apply:
  # `set_actor` maps current_user -> actor unconditionally, so BearerPlug
  # (which sets the actor itself) must run after it; ApiKey.Plug 401s on a
  # Bearer header it cannot understand, so it runs last and only when nothing
  # upstream established an actor.
  defp load_session_jwt(conn) do
    Helpers.retrieve_from_bearer(conn, :ops_center)
  end

  defp set_actor_from_session(conn) do
    Helpers.set_actor(conn, :user)
  end

  defp load_oauth_access_token(conn) do
    BearerPlug.call(conn, @oauth_bearer_plug_opts)
  end

  defp load_api_key(conn) do
    if Ash.PlugHelpers.get_actor(conn) do
      conn
    else
      AshAuthentication.Strategy.ApiKey.Plug.call(conn, @api_key_plug_opts)
    end
  end
end

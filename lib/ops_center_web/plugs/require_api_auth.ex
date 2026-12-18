defmodule OpsCenterWeb.Plugs.RequireApiAuth do
  @moduledoc """
  Plug that requires a valid Bearer token for API endpoints.
  Returns 401 if no authenticated user is present.

  Accepts three credential shapes: an ash_authentication session JWT
  (`load_from_bearer`), a personal api-key (`ApiKey.Plug`), and an OAuth2
  access token from `OpsCenter.Oauth2Server` (BearerPlug, which sets the
  actor but not `:current_user` — bridged here).

  B-1458 (SEC-07): an actor that *exists* is not enough. A rejected account's
  credentials must be refused here — the browser pipeline (LiveUserAuth)
  already enforces `status == :active`; this closes the API and MCP paths,
  which have no other active-account gate.
  """
  import Plug.Conn

  alias OpsCenter.Accounts.User

  require Logger

  def init(opts), do: opts

  def call(conn, _opts) do
    case current_user(conn) do
      nil ->
        conn
        |> put_status(:unauthorized)
        |> Phoenix.Controller.json(%{error: "Authentication required"})
        |> halt()

      user ->
        if active_account?(user) do
          assign(conn, :current_user, user)
        else
          Logger.warning(
            "RequireApiAuth: refusing credential for non-active account user_id=#{user.id} status=#{user.status}"
          )

          conn
          |> put_status(:unauthorized)
          |> Phoenix.Controller.json(%{error: "Account is not active"})
          |> halt()
        end
    end
  end

  defp current_user(conn) do
    conn.assigns[:current_user] || Ash.PlugHelpers.get_actor(conn)
  end

  defp active_account?(%User{status: :active}), do: true
  # A known User whose account is not active: refused. Anything else (an
  # actor shape we don't recognise) keeps the existing pass-through semantics.
  defp active_account?(%User{}), do: false
  defp active_account?(_other), do: true
end

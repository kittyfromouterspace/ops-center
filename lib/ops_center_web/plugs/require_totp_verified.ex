defmodule OpsCenterWeb.Plugs.RequireTotpVerified do
  @moduledoc """
  B-4842: enforce the TOTP second factor on every `:browser` route, not only
  on LiveViews.

  After the password step, `AuthController.success/4` stores the user in the
  session with `totp_verified: false` and redirects to `/totp-verify`. Until
  this plug existed, only `LiveUserAuth` checked that flag, so controller
  routes on the browser pipeline — the OAuth consent flow (which mints an API
  token) and the GitHub connect flow — accepted a half-authenticated session.

  A user with TOTP enabled whose session is not verified is redirected to
  `/totp-verify`. The routes needed to finish (or abandon) sign-in are exempt.
  """

  import Phoenix.Controller, only: [redirect: 2]
  import Plug.Conn

  @exempt_exact ~w(/totp-verify /totp-callback /sign-out /sign-in /reset)
  # AshAuthentication's own strategy routes (password sign-in, reset, confirm).
  # NOT the whole /auth prefix: /auth/github/* is the GitHub connect flow.
  @exempt_prefixes ~w(/auth/user/ /reset/)

  def init(opts), do: opts

  def call(conn, _opts) do
    case conn.assigns[:current_user] do
      %{totp_enabled: true} ->
        if get_session(conn, :totp_verified) == true or exempt?(conn.request_path) do
          conn
        else
          conn
          |> redirect(to: "/totp-verify")
          |> halt()
        end

      _ ->
        conn
    end
  end

  defp exempt?(path) do
    path in @exempt_exact or Enum.any?(@exempt_prefixes, &String.starts_with?(path, &1))
  end
end

defmodule OpsCenterWeb.TotpController do
  @moduledoc """
  Completes the TOTP second factor after TotpVerifyLive has verified a code.

  The LiveView cannot write the session cookie, so completion rides this
  endpoint — but the flag is ONLY flipped for a server-signed, short-lived
  proof minted by TotpVerifyLive after a successful code check, bound to the
  signed-in user. A bare `?verified=true` used to flip the flag, which was a
  2FA bypass: anyone with a stolen password could GET the callback and mint a
  verified session without ever seeing an authenticator.
  """

  use OpsCenterWeb, :controller

  @max_age 60

  def callback(conn, %{"proof" => proof}) do
    user = conn.assigns[:current_user]

    with %{} = user <- user,
         {:ok, %{user_id: user_id} = verified} when user_id == user.id <-
           Phoenix.Token.verify(OpsCenterWeb.Endpoint, "totp_verify", proof, max_age: @max_age) do
      # B-5106: a step-up confirmation carries where to go back to (a local
      # path only); sign-in uses the page parked in the session.
      return_to =
        if Map.has_key?(verified, :return_to),
          do: OpsCenterWeb.StepUp.safe_return_to(verified.return_to) || ~p"/",
          else: get_session(conn, :return_to) || ~p"/"

      conn
      |> put_session(:totp_verified, true)
      # B-5106: when the code was last confirmed, for step-up checks.
      |> put_session(:totp_verified_at, System.os_time(:second))
      |> delete_session(:return_to)
      |> put_flash(:info, "Identity verified")
      |> redirect(to: return_to)
    else
      _ ->
        # No user, bad/expired proof, or a proof minted for someone else —
        # never flip the flag.
        redirect(conn, to: ~p"/totp-verify")
    end
  end

  def callback(conn, _params) do
    redirect(conn, to: ~p"/totp-verify")
  end
end

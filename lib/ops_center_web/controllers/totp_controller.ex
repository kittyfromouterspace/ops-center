defmodule OpsCenterWeb.TotpController do
  @moduledoc """
  The TOTP second factor at sign-in, as a plain page (B-5392).

  `GET /totp-verify` renders two native POST forms (authenticator code, backup
  code); `POST /totp-verify` checks the code and writes `totp_verified` and
  `totp_verified_at` to the session. Nothing here needs JavaScript, so a
  password manager that fills and submits the form the moment the page loads
  works, and the code never travels in a URL: this was a LiveView whose form
  had `phx-submit` only, and a submit before the socket joined became
  `GET /totp-verify?code=NNNNNN`.

  The session flags are written only here, after a code check for the
  signed-in user. Nothing else may set them: an endpoint that flipped
  `totp_verified` from a query parameter was once a 2FA bypass.

  A step-up (B-5106) does not come here any more: `OpsCenterWeb.StepUp` asks
  for the code on the page the action is on (B-5393).
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Accounts.SecondFactor
  alias OpsCenterWeb.StepUp

  plug :put_layout, false
  plug :require_totp_user

  def new(conn, _params) do
    if get_session(conn, :totp_verified) == true do
      redirect(conn, to: ~p"/")
    else
      render_page(conn, nil, false)
    end
  end

  def create(conn, params) do
    {input, backup?} =
      case params do
        %{"backup_code" => code} when is_binary(code) -> {{:backup_code, code}, true}
        %{"code" => code} when is_binary(code) -> {{:code, code}, false}
        _ -> {{:code, ""}, false}
      end

    case SecondFactor.verify(conn.assigns.current_user, input, meta(conn)) do
      :ok ->
        verified(conn)

      {:error, :locked} = refused ->
        conn
        |> put_status(:too_many_requests)
        |> render_page(SecondFactor.message(refused), backup?)

      {:error, :invalid, _left} = refused ->
        conn
        |> put_status(:unprocessable_entity)
        |> render_page(SecondFactor.message(refused), backup?)
    end
  end

  # No user: sign in first. A user without TOTP has no second factor to give.
  defp require_totp_user(conn, _opts) do
    case conn.assigns[:current_user] do
      %{totp_enabled: true} -> conn
      nil -> conn |> redirect(to: ~p"/sign-in") |> halt()
      _ -> conn |> redirect(to: ~p"/") |> halt()
    end
  end

  defp verified(conn) do
    # Back to the page AuthController parked in the session. Local paths only.
    return_to = StepUp.safe_return_to(get_session(conn, :return_to))

    conn
    |> put_session(:totp_verified, true)
    # B-5106: when the code was last confirmed, for step-up checks.
    |> put_session(:totp_verified_at, System.os_time(:second))
    |> delete_session(:return_to)
    |> put_flash(:info, "Identity verified")
    |> redirect(to: return_to || ~p"/")
  end

  defp render_page(conn, error, backup_open?) do
    render(conn, :new,
      page_title: "Two-factor authentication",
      error: error,
      backup_open: backup_open?
    )
  end

  defp meta(conn) do
    %{
      ip_address: conn.remote_ip |> :inet.ntoa() |> to_string(),
      user_agent: conn |> get_req_header("user-agent") |> List.first()
    }
  end
end

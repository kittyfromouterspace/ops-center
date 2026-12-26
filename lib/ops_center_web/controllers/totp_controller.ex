defmodule OpsCenterWeb.TotpController do
  @moduledoc """
  The TOTP second factor, as a plain page (B-5392).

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

  A step-up (B-5106) uses the same page with `step_up=1&return_to=<page>`: a
  verified session confirms a fresh code and goes back to where it came from.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Accounts.AuthEvent
  alias OpsCenter.Accounts.BackupCode
  alias OpsCenter.Accounts.TOTP
  alias OpsCenterWeb.StepUp

  @max_attempts 5
  @lockout_ms 300_000

  plug :put_layout, false
  plug :require_totp_user

  def new(conn, params) do
    if get_session(conn, :totp_verified) == true and not step_up?(params) do
      redirect(conn, to: ~p"/")
    else
      render_page(conn, params, nil)
    end
  end

  def create(conn, params) do
    user = conn.assigns.current_user

    case OpsCenter.RateLimiter.hit("totp_verify:#{user.id}", @lockout_ms, @max_attempts) do
      {:deny, _limit} ->
        log(user, "totp_locked", conn)

        conn
        |> put_status(:too_many_requests)
        |> render_page(params, "Too many attempts. Try again in 5 minutes.")

      {:allow, count} ->
        case check(user, params) do
          {:ok, event} ->
            log(user, event, conn)
            verified(conn, params)

          {:error, event, message} ->
            log(user, event, conn, %{attempt: count})
            remaining = @max_attempts - count

            message =
              if remaining > 0,
                do: "#{message} #{remaining} attempt(s) remaining.",
                else: message

            conn
            |> put_status(:unprocessable_entity)
            |> render_page(params, message)
        end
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

  defp check(user, %{"backup_code" => code}) when is_binary(code) do
    code = code |> String.trim() |> String.downcase()

    with {:ok, backup_codes} <- BackupCode.list_for_user(user.id, authorize?: false),
         %{} = match <- Enum.find(backup_codes, &TOTP.verify_backup_code(code, &1.code_hash)),
         # authz: the signed-in user's own unused backup code, after a match
         {:ok, _used} <- BackupCode.use_code(match, authorize?: false) do
      {:ok, "backup_code_used"}
    else
      _ -> {:error, "backup_code_failed", "Invalid backup code."}
    end
  end

  defp check(user, %{"code" => code}) when is_binary(code) do
    if TOTP.valid_code?(user.totp_secret, String.trim(code)),
      do: {:ok, "totp_verified"},
      else: {:error, "totp_failed", "Invalid code."}
  end

  defp check(_user, _params), do: {:error, "totp_failed", "Enter a code."}

  defp verified(conn, params) do
    # Sign-in returns to the page AuthController parked in the session; a
    # step-up returns to the page named in the form. Local paths only.
    return_to =
      if step_up?(params),
        do: StepUp.safe_return_to(params["return_to"]),
        else: StepUp.safe_return_to(get_session(conn, :return_to))

    conn
    |> put_session(:totp_verified, true)
    # B-5106: when the code was last confirmed, for step-up checks.
    |> put_session(:totp_verified_at, System.os_time(:second))
    |> delete_session(:return_to)
    |> put_flash(:info, "Identity verified")
    |> redirect(to: return_to || ~p"/")
  end

  defp render_page(conn, params, error) do
    step_up? = step_up?(params)

    render(conn, :new,
      page_title: "Verify Identity",
      error: error,
      step_up: step_up?,
      return_to: if(step_up?, do: StepUp.safe_return_to(params["return_to"])),
      backup_open: is_binary(params["backup_code"])
    )
  end

  defp step_up?(params), do: params["step_up"] == "1"

  defp log(user, event_type, conn, metadata \\ %{}) do
    AuthEvent.log_event(%{
      user_id: user.id,
      event_type: event_type,
      ip_address: conn.remote_ip |> :inet.ntoa() |> to_string(),
      user_agent: conn |> get_req_header("user-agent") |> List.first(),
      metadata: metadata
    })
  rescue
    _ -> :ok
  end
end

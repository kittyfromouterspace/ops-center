defmodule OpsCenterWeb.AuthController do
  use OpsCenterWeb, :controller
  use AshAuthentication.Phoenix.Controller

  alias OpsCenter.Accounts.AuthEvent
  alias OpsCenterWeb.AuthPageController

  # A REQUEST action (password reset request, magic-link request) signs
  # nobody in: AshAuthentication calls success/4 with no user once the email
  # is on its way. Answer the same whether or not the address exists — this
  # crashed with BadMapError on `user.id` and showed the requester a 500
  # (2026-10-21, B-2193).
  def success(conn, _activity, nil, _token) do
    conn
    |> put_flash(
      :info,
      "If an account exists for that email, you will receive a link shortly."
    )
    |> redirect(to: ~p"/sign-in")
  end

  def success(conn, activity, user, _token) do
    return_to = get_session(conn, :return_to) || ~p"/"

    {event_type, message} =
      case activity do
        {:confirm_new_user, :confirm} ->
          {"email_confirmed", "Your email address has now been confirmed"}

        {:password, :reset} ->
          {"password_reset", "Your password has successfully been reset"}

        {:password, :sign_in} ->
          {"login_success", "You are now signed in"}

        {:magic_link, :sign_in} ->
          {"login_success_magic_link", "You are now signed in"}

        _ ->
          {"login_success", "You are now signed in"}
      end

    log_auth_event(user.id, event_type, conn)

    # For email confirmation, redirect to sign-in with pending message
    if activity == {:confirm_new_user, :confirm} && user.status != :active do
      conn
      |> put_flash(:info, "Email confirmed. Your account is pending admin approval.")
      |> redirect(to: ~p"/sign-in")
    else
      # Block non-active users from signing in
      case user.status do
        :active ->
          conn = conn |> store_in_session(user) |> assign(:current_user, user)

          cond do
            # Every way in asks a TOTP user for the code, a confirmation
            # link included (B-5405): the link arrives by mail, and the
            # second factor is there for the case that the mailbox is not
            # the user's alone.
            user.totp_enabled ->
              conn
              |> put_session(:totp_verified, false)
              |> put_session(:return_to, return_to)
              |> redirect(to: ~p"/totp-verify")

            # B-5405: a password was just chosen (invitation or reset) and
            # there is no second factor yet. Sensitive actions need one, so
            # lead on to its setup.
            activity == {:password, :reset} ->
              conn
              |> delete_session(:return_to)
              |> put_session(:totp_verified, true)
              |> put_flash(
                :info,
                "Your password is set. Set up two-factor authentication next: sensitive actions need it."
              )
              |> redirect(to: ~p"/security")

            true ->
              conn
              |> delete_session(:return_to)
              |> put_session(:totp_verified, true)
              |> put_flash(:info, message)
              |> redirect(to: return_to)
          end

        :pending ->
          log_auth_event(user.id, "login_blocked_pending", conn)

          conn
          |> put_flash(
            :error,
            "Account pending admin approval. Please wait for an administrator to activate your account."
          )
          |> redirect(to: ~p"/sign-in")

        :rejected ->
          log_auth_event(user.id, "login_blocked_rejected", conn)

          conn
          |> put_flash(:error, "Account access has been denied. Contact an administrator.")
          |> redirect(to: ~p"/sign-in")

        # B-5399. Any status that is not listed above is refused as well.
        _deactivated ->
          log_auth_event(user.id, "login_blocked_deactivated", conn)

          conn
          |> put_flash(:error, "This account is deactivated. Ask an admin to reactivate it.")
          |> redirect(to: ~p"/sign-in")
      end
    end
  end

  @dead_link "This link was already used or has expired. Ask for a new one."

  # B-5407: a link from a mail that no longer works, or a password the reset
  # refused. The person gets told which, on the page where they can act on it;
  # before, every failure read "Incorrect email or password" on /sign-in.
  def failure(conn, {:password, :reset}, reason) do
    token = get_in(conn.params, ["user", "reset_token"])
    log_auth_event(nil, "login_failed", conn)

    {message, to} =
      if AuthPageController.link_valid?(token, :password_reset) do
        password_problem(reason, token)
      else
        {@dead_link, ~p"/reset"}
      end

    conn
    |> put_flash(:error, message)
    |> redirect(to: to)
  end

  def failure(conn, {:magic_link, :sign_in}, _reason) do
    log_auth_event(nil, "login_failed", conn)

    conn
    |> put_flash(:error, @dead_link)
    |> redirect(to: ~p"/sign-in/link")
  end

  def failure(conn, {:confirm_new_user, :confirm}, _reason) do
    log_auth_event(nil, "login_failed", conn)

    conn
    |> put_flash(:error, "This link was already used or has expired.")
    |> redirect(to: ~p"/sign-in")
  end

  def failure(conn, activity, reason) do
    {event_type, message} =
      case {activity, reason} do
        {_,
         %AshAuthentication.Errors.AuthenticationFailed{
           caused_by: %Ash.Error.Forbidden{
             errors: [%AshAuthentication.Errors.CannotConfirmUnconfirmedUser{}]
           }
         }} ->
          {"login_failed_unconfirmed",
           """
           You have already signed in another way, but have not confirmed your account.
           You can confirm your account using the link we sent to you, or by resetting your password.
           """}

        _ ->
          {"login_failed", "Incorrect email or password"}
      end

    log_auth_event(nil, event_type, conn)

    conn
    |> put_flash(:error, message)
    |> redirect(to: ~p"/sign-in")
  end

  # What a reset with a working link was refused for, and where the person
  # can act on it: a password that breaks a rule goes back to the form. The
  # fields come from the action's own errors, so this follows `User`.
  defp password_problem(reason, token) do
    fields = error_fields(reason)
    form = ~p"/password-reset/#{token}"

    cond do
      # B-5399: a deactivated account gets no new password, whatever is typed.
      :status in fields ->
        {"This account is deactivated. Ask an admin to reactivate it.", ~p"/sign-in"}

      # A password the action refuses also fails the comparison, so ask
      # about the password itself first.
      :password in fields ->
        {"The password needs at least 8 characters.", form}

      :password_confirmation in fields ->
        {"The two passwords are not the same.", form}

      true ->
        {"The password could not be saved. Ask for a new link.", ~p"/reset"}
    end
  end

  defp error_fields(%{errors: errors}) when is_list(errors), do: Enum.flat_map(errors, &error_fields/1)

  defp error_fields(%{caused_by: %{} = cause} = error), do: own_field(error) ++ error_fields(cause)

  defp error_fields(error), do: own_field(error)

  defp own_field(%{field: field}) when is_atom(field) and not is_nil(field), do: [field]
  defp own_field(_error), do: []

  def sign_out(conn, _params) do
    if user = conn.assigns[:current_user] do
      log_auth_event(user.id, "sign_out", conn)
    end

    conn
    |> clear_session(:ops_center)
    |> put_flash(:info, "You are signed out.")
    |> redirect(to: ~p"/sign-in")
  end

  defp log_auth_event(user_id, event_type, conn) do
    ip = conn.remote_ip |> :inet.ntoa() |> to_string()
    user_agent = conn |> get_req_header("user-agent") |> List.first()

    AuthEvent.log_event(%{
      user_id: user_id,
      event_type: event_type,
      ip_address: ip,
      user_agent: user_agent,
      metadata: %{}
    })
  rescue
    _ -> :ok
  end
end

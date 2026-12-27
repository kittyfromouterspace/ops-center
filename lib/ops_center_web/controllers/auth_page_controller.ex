defmodule OpsCenterWeb.AuthPageController do
  @moduledoc """
  The pages a person sees before the app (B-5407): sign in, ask for a reset
  or sign-in link, choose a password, confirm an email, sign out.

  They are plain pages with native forms that post to AshAuthentication's
  routes under `/auth`, so the library still does the authentication, the
  tokens and the mails; `OpsCenterWeb.AuthController` gets the outcome. Native
  forms carry the `autocomplete` values a password manager needs and work
  before any JavaScript has run (the reason `/totp-verify` became a controller
  page in B-5392).

  A page that a mailed link leads to checks the link before it shows a form,
  so a used or expired link gets an explanation and a way to a new one.
  Nothing here signs anybody in or out: every action is a `GET` that renders.
  """

  use OpsCenterWeb, :controller

  alias AshAuthentication.Info
  alias AshAuthentication.Jwt
  alias OpsCenter.Accounts.User

  plug :put_layout, false
  plug :redirect_signed_in when action in [:sign_in, :sign_in_link, :reset_request]

  def sign_in(conn, _params), do: render(conn, :sign_in, page_title: "Sign in")

  def sign_in_link(conn, _params), do: render(conn, :sign_in_link, page_title: "Sign in with a link")

  def reset_request(conn, _params), do: render(conn, :reset_request, page_title: "Reset your password")

  def choose_password(conn, %{"token" => token}) do
    if link_valid?(token, :password_reset) do
      render(conn, :choose_password, page_title: "Choose your password", token: token)
    else
      dead_link(conn, :password_reset)
    end
  end

  def confirm(conn, %{"token" => token}) do
    if link_valid?(token, :confirm) do
      render(conn, :confirm, page_title: "Confirm your email", token: token)
    else
      dead_link(conn, :confirm)
    end
  end

  def magic_link(conn, %{"token" => token}) do
    if link_valid?(token, :magic_link) do
      render(conn, :magic_link, page_title: "Sign in", token: token)
    else
      dead_link(conn, :magic_link)
    end
  end

  # A GET must not end a session: any link or image on another site could
  # sign a person out. The page has one button that sends the DELETE.
  def sign_out(conn, _params) do
    case conn.assigns[:current_user] do
      nil -> redirect(conn, to: ~p"/sign-in")
      user -> render(conn, :sign_out, page_title: "Sign out", email: to_string(user.email))
    end
  end

  @doc """
  Whether `token` is a link of this `kind` that still works: signed by this
  instance, not expired, not used, and issued for that purpose. A sign-in link
  is not a reset link.
  """
  @spec link_valid?(term(), :password_reset | :confirm | :magic_link) :: boolean()
  def link_valid?(token, kind) when is_binary(token) do
    expected = to_string(link_action(kind))

    case Jwt.verify(token, User) do
      {:ok, %{"act" => ^expected}, _resource} -> true
      _ -> false
    end
  end

  def link_valid?(_token, _kind), do: false

  defp link_action(:password_reset), do: Info.strategy!(User, :password).resettable.password_reset_action_name

  defp link_action(:confirm), do: Info.strategy!(User, :confirm_new_user).confirm_action_name
  defp link_action(:magic_link), do: Info.strategy!(User, :magic_link).sign_in_action_name

  defp dead_link(conn, kind) do
    render(conn, :dead_link, page_title: "This link no longer works", kind: kind)
  end

  defp redirect_signed_in(conn, _opts) do
    if conn.assigns[:current_user] do
      conn |> redirect(to: ~p"/") |> halt()
    else
      conn
    end
  end
end

defmodule OpsCenterWeb.InvitationFlowTest do
  @moduledoc """
  B-5405: the invitation link ends in a signed-in session with a password the
  operator chose, and leads on to two-factor setup. Also here: a confirmation
  link must not stand in for the second factor.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Swoosh.TestAssertions

  alias AshAuthentication.Info
  alias AshAuthentication.Strategy.Password
  alias OpsCenter.Accounts.User

  @password "a-password-they-chose-1"

  # Each test gets its own address: these routes share a rate limit bucket per
  # remote address (see OpsCenterWeb.AuthRequestTest).
  defp from(conn, n), do: %{conn | remote_ip: {198, 51, 100, 100 + n}}

  defp last_link(pattern) do
    assert_received {:email, %Swoosh.Email{text_body: body}}
    assert [_, token] = Regex.run(pattern, body)
    token
  end

  defp reset(conn, token) do
    post(conn, "/auth/user/password/reset", %{
      "user" => %{
        "reset_token" => token,
        "password" => @password,
        "password_confirmation" => @password
      }
    })
  end

  defp enable_totp(user) do
    user
    |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: NimbleTOTP.secret()}, authorize?: false)
    |> Ash.update!()
  end

  test "the invitation link signs the operator in and leads to two-factor setup", %{conn: conn} do
    admin = create_admin(%{platform_role: :admin})
    assert_email_sent()

    invited = User.invite!("invited-flow@example.com", actor: admin)
    User.approve_user!(invited, actor: admin)
    token = last_link(~r{/password-reset/([\w.\-]+)})

    page = conn |> from(1) |> get("/password-reset/#{token}")
    assert html_response(page, 200)

    conn = conn |> from(1) |> reset(token)

    assert redirected_to(conn) == "/security"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "two-factor"
    assert get_session(conn, :totp_verified) == true

    home = conn |> recycle() |> from(1) |> get("/nav")
    assert home.status == 200
  end

  test "a password reset by a user with TOTP still asks for the code", %{conn: conn} do
    user = enable_totp(create_user())
    assert_email_sent()

    {:ok, token} = Password.reset_token_for(Info.strategy!(User, :password), user)
    conn = conn |> from(2) |> reset(token)

    assert redirected_to(conn) == "/totp-verify"
    assert get_session(conn, :totp_verified) == false
  end

  test "a confirmation link does not replace the second factor", %{conn: conn} do
    user = create_user()
    token = last_link(~r{/confirm_new_user/([\w.\-]+)})
    enable_totp(user)

    conn = conn |> from(3) |> post("/auth/user/confirm_new_user", %{"confirm" => token})

    assert redirected_to(conn) == "/totp-verify"
    assert get_session(conn, :totp_verified) == false
  end

  test "a confirmation link still signs in a user without TOTP", %{conn: conn} do
    _user = create_user()
    token = last_link(~r{/confirm_new_user/([\w.\-]+)})

    conn = conn |> from(4) |> post("/auth/user/confirm_new_user", %{"confirm" => token})

    assert redirected_to(conn) == "/"
    assert get_session(conn, :totp_verified) == true
  end
end

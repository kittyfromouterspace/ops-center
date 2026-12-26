defmodule OpsCenterWeb.AuthPagesTest do
  @moduledoc """
  B-5407: every page before the app is a plain controller page in one layout
  (logo, name, one card, one heading, one sentence), with native forms that
  post to AshAuthentication's routes under `/auth`. The library still does the
  authentication, the tokens and the mails.

  Not async: mails are asserted from the process mailbox, and the auth routes
  share a rate limit bucket per remote address.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Swoosh.TestAssertions

  alias AshAuthentication.Info
  alias AshAuthentication.Strategy.MagicLink
  alias AshAuthentication.Strategy.Password
  alias OpsCenter.Accounts.User

  @password "Password123!"
  @new_password "a-password-they-chose-1"

  # Each test gets its own documentation address (RFC 5737), so the one test
  # that switches the rate limit on has a bucket of its own.
  defp from(conn, n), do: %{conn | remote_ip: {203, 0, 113, n}}

  defp doc(conn), do: conn |> html_response(conn.status) |> LazyHTML.from_document()

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  defp text(doc, selector) do
    doc
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp flash(conn, kind), do: Phoenix.Flash.get(conn.assigns.flash, kind)

  defp user_without_mail(attrs \\ %{}) do
    user = create_user(attrs)
    assert_email_sent()
    user
  end

  defp reset_token(user) do
    {:ok, token} = Password.reset_token_for(Info.strategy!(User, :password), user)
    token
  end

  defp magic_token(user) do
    {:ok, token} = MagicLink.request_token_for(Info.strategy!(User, :magic_link), user)
    token
  end

  defp confirm_token do
    assert_received {:email, %Swoosh.Email{text_body: body}}
    assert [_, token] = Regex.run(~r{/confirm_new_user/([\w.\-]+)}, body)
    token
  end

  defp enable_totp(user) do
    user
    |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: NimbleTOTP.secret()}, authorize?: false)
    |> Ash.update!()
  end

  # What every page in the flow has in common.
  defp assert_auth_page(conn, heading) do
    doc = doc(conn)

    assert conn.status == 200
    assert count(doc, "#auth-brand img[src='/images/ops-center-mark.svg']") == 1
    assert text(doc, "#auth-brand") =~ "OpsCenter"
    assert count(doc, "h1") == 1
    assert text(doc, "h1") == heading
    assert text(doc, "title") == "#{heading} · OpsCenter"
    assert count(doc, "#auth-lead") == 1
    # Native forms only: nothing waits for a LiveView socket.
    assert count(doc, "[data-phx-main]") == 0
    assert count(doc, "form[phx-submit]") == 0
    assert count(doc, "form[phx-change]") == 0

    for form <- LazyHTML.query(doc, "form[method='post']") do
      assert count(form, "input[type='hidden'][name='_csrf_token']") == 1
    end

    doc
  end

  describe "GET /sign-in" do
    test "is one form with email and password and their autocomplete values", %{conn: conn} do
      doc = conn |> from(1) |> get("/sign-in") |> assert_auth_page("Sign in")

      form = "form#sign-in-form[action='/auth/user/password/sign_in'][method='post']"
      assert count(doc, form) == 1
      assert count(doc, "input[type='email']") == 1

      assert count(
               doc,
               "#{form} input[type='email'][name='user[email]'][autocomplete='username'][required]"
             ) == 1

      assert count(
               doc,
               "#{form} input[type='password'][name='user[password]'][autocomplete='current-password'][required]"
             ) == 1

      assert count(doc, "a[href='/reset']") == 1
      assert count(doc, "a[href='/sign-in/link']") == 1
    end

    test "sends a signed-in user to the app", %{conn: conn} do
      conn = conn |> log_in_user(create_user()) |> from(2) |> get("/sign-in")
      assert redirected_to(conn) == "/"
    end

    test "shows a flash message inside the card", %{conn: conn} do
      conn =
        conn
        |> from(3)
        |> post("/auth/user/password/sign_in", %{
          "user" => %{"email" => "nobody@example.org", "password" => "wrong"}
        })

      assert redirected_to(conn) == "/sign-in"

      doc = conn |> recycle() |> from(3) |> get("/sign-in") |> doc()
      assert text(doc, "#auth-card [role='alert']") == "Incorrect email or password"
    end
  end

  describe "signing in with a password" do
    test "the form's post signs the user in", %{conn: conn} do
      user = create_user()

      conn =
        conn
        |> from(10)
        |> post("/auth/user/password/sign_in", %{
          "user" => %{"email" => to_string(user.email), "password" => @password}
        })

      assert redirected_to(conn) == "/"
      assert get_session(conn, :totp_verified) == true
      assert conn |> recycle() |> from(10) |> get("/nav") |> Map.fetch!(:status) == 200
    end

    test "a user with a second factor is asked for it", %{conn: conn} do
      user = enable_totp(create_user())

      conn =
        conn
        |> from(11)
        |> post("/auth/user/password/sign_in", %{
          "user" => %{"email" => to_string(user.email), "password" => @password}
        })

      assert redirected_to(conn) == "/totp-verify"
      assert get_session(conn, :totp_verified) == false
    end

    test "a wrong password and an unknown address answer the same", %{conn: conn} do
      user = create_user()

      answer = fn email, n ->
        conn =
          conn
          |> from(n)
          |> post("/auth/user/password/sign_in", %{
            "user" => %{"email" => email, "password" => "not-the-password"}
          })

        {conn.status, redirected_to(conn), flash(conn, :error)}
      end

      known = answer.(to_string(user.email), 12)
      assert {302, "/sign-in", "Incorrect email or password"} = known
      assert known == answer.("nobody@example.org", 13)
    end

    test "the rate limit applies to the form's post", %{conn: conn} do
      # The suite runs with the limiter off (config/test.exs); this test
      # switches it on, as OpsCenterWeb.Plugs.RateLimitTest does.
      previous = Application.get_env(:ops_center, :disable_rate_limit)
      Application.put_env(:ops_center, :disable_rate_limit, false)
      on_exit(fn -> Application.put_env(:ops_center, :disable_rate_limit, previous) end)

      attempt = fn ->
        conn
        |> from(14)
        |> post("/auth/user/password/sign_in", %{
          "user" => %{"email" => "nobody@example.org", "password" => "x"}
        })
      end

      for _ <- 1..10, do: assert(attempt.().status == 302)
      assert attempt.().status == 429
    end
  end

  describe "GET /reset" do
    test "asks for the email only", %{conn: conn} do
      doc = conn |> from(20) |> get("/reset") |> assert_auth_page("Reset your password")

      form = "form#reset-request-form[action='/auth/user/password/reset_request'][method='post']"
      assert count(doc, form) == 1
      assert count(doc, "input[type='email']") == 1

      assert count(
               doc,
               "#{form} input[type='email'][name='user[email]'][autocomplete='username'][required]"
             ) == 1

      assert count(doc, "input[type='password']") == 0
      assert count(doc, "a[href='/sign-in']") == 1
    end
  end

  # B-5406 covered this on the library's LiveView page, which is gone: the
  # page a request leads to reads the same for an address with an account and
  # for one without. (The POST itself: OpsCenterWeb.AuthRequestTest.)
  for {path, n} <- [
        {"/auth/user/password/reset_request", 21},
        {"/auth/user/magic_link/request", 23}
      ] do
    test "after POST #{path} an existing and an unknown address read the same notice", %{
      conn: conn
    } do
      user = user_without_mail()

      notice = fn email, n ->
        conn = conn |> from(n) |> post(unquote(path), %{"user" => %{"email" => email}})
        assert redirected_to(conn) == "/sign-in"

        conn
        |> recycle()
        |> from(n)
        |> get("/sign-in")
        |> doc()
        |> text("#auth-card [role='status']")
      end

      known = notice.(to_string(user.email), unquote(n))
      assert known =~ "If an account exists"
      assert known == notice.("nobody@example.org", unquote(n) + 1)
    end
  end

  describe "GET /sign-in/link" do
    test "asks for the email only", %{conn: conn} do
      doc = conn |> from(25) |> get("/sign-in/link") |> assert_auth_page("Sign in with a link")

      form = "form#sign-in-link-form[action='/auth/user/magic_link/request'][method='post']"
      assert count(doc, form) == 1

      assert count(
               doc,
               "#{form} input[type='email'][name='user[email]'][autocomplete='username'][required]"
             ) == 1

      assert count(doc, "a[href='/sign-in']") == 1
    end

    test "sends a signed-in user to the app", %{conn: conn} do
      conn = conn |> log_in_user(create_user()) |> from(26) |> get("/sign-in/link")
      assert redirected_to(conn) == "/"
    end
  end

  describe "GET /password-reset/:token" do
    test "asks for a new password twice", %{conn: conn} do
      token = reset_token(user_without_mail())

      doc =
        conn
        |> from(30)
        |> get("/password-reset/#{token}")
        |> assert_auth_page("Choose your password")

      form = "form#choose-password-form[action='/auth/user/password/reset'][method='post']"
      assert count(doc, form) == 1

      assert count(
               doc,
               "#{form} input[type='hidden'][name='user[reset_token]'][value='#{token}']"
             ) == 1

      for field <- ~w(password password_confirmation) do
        assert count(
                 doc,
                 "#{form} input[type='password'][name='user[#{field}]'][autocomplete='new-password'][required]"
               ) == 1
      end
    end

    test "a used link says so and offers a new one", %{conn: conn} do
      user = user_without_mail()
      token = reset_token(user)

      reset =
        conn
        |> from(31)
        |> post("/auth/user/password/reset", %{
          "user" => %{
            "reset_token" => token,
            "password" => @new_password,
            "password_confirmation" => @new_password
          }
        })

      assert redirected_to(reset) == "/security"

      doc =
        build_conn()
        |> from(31)
        |> get("/password-reset/#{token}")
        |> assert_auth_page("This link no longer works")

      assert text(doc, "#auth-lead") =~ "already used or has expired"
      refute text(doc, "#auth-card") =~ "is not valid"
      assert count(doc, "form#choose-password-form") == 0
      assert count(doc, "input[type='password']") == 0
      assert count(doc, "#auth-card a[href='/reset']") == 1
    end

    test "a link that is no token at all gets the same page", %{conn: conn} do
      doc =
        conn
        |> from(32)
        |> get("/password-reset/not-a-token")
        |> assert_auth_page("This link no longer works")

      assert count(doc, "form#choose-password-form") == 0
    end

    test "a sign-in link is not accepted as a reset link", %{conn: conn} do
      token = magic_token(user_without_mail())

      doc =
        conn
        |> from(33)
        |> get("/password-reset/#{token}")
        |> assert_auth_page("This link no longer works")

      assert count(doc, "form#choose-password-form") == 0
    end

    # The page for a link that no longer works sends people to /reset. That
    # must also work for somebody who was invited and never chose a password.
    test "an invited user who never chose a password gets a new link from a reset request", %{
      conn: conn
    } do
      admin = create_admin(%{platform_role: :admin})
      invited = User.invite!("invited-again@example.org", actor: admin)
      User.approve_user!(invited, actor: admin)
      assert_email_sent()
      assert_email_sent()
      refute_email_sent()

      conn =
        conn
        |> from(37)
        |> post("/auth/user/password/reset_request", %{
          "user" => %{"email" => "invited-again@example.org"}
        })

      assert redirected_to(conn) == "/sign-in"
      assert_email_sent(fn email -> assert email.text_body =~ "/password-reset/" end)
    end

    test "posting a used link leads to the page for a new one", %{conn: conn} do
      conn =
        conn
        |> from(34)
        |> post("/auth/user/password/reset", %{
          "user" => %{
            "reset_token" => "not-a-token",
            "password" => @new_password,
            "password_confirmation" => @new_password
          }
        })

      assert redirected_to(conn) == "/reset"
      assert flash(conn, :error) =~ "already used or has expired"
    end

    test "two different passwords lead back to the same page with a message", %{conn: conn} do
      user = user_without_mail()
      token = reset_token(user)

      conn =
        conn
        |> from(35)
        |> post("/auth/user/password/reset", %{
          "user" => %{
            "reset_token" => token,
            "password" => @new_password,
            "password_confirmation" => @new_password <> "x"
          }
        })

      assert redirected_to(conn) == "/password-reset/#{token}"
      assert flash(conn, :error) == "The two passwords are not the same."

      # The link still works afterwards.
      doc = conn |> recycle() |> from(35) |> get("/password-reset/#{token}") |> doc()
      assert count(doc, "form#choose-password-form") == 1
      assert text(doc, "#auth-card [role='alert']") == "The two passwords are not the same."
    end

    test "a password that is too short leads back with a message", %{conn: conn} do
      token = reset_token(user_without_mail())

      conn =
        conn
        |> from(36)
        |> post("/auth/user/password/reset", %{
          "user" => %{
            "reset_token" => token,
            "password" => "short",
            "password_confirmation" => "short"
          }
        })

      assert redirected_to(conn) == "/password-reset/#{token}"
      assert flash(conn, :error) =~ "at least 8 characters"
    end
  end

  describe "GET /confirm_new_user/:token" do
    test "explains and has one button", %{conn: conn} do
      create_user()
      token = confirm_token()

      doc =
        conn
        |> from(40)
        |> get("/confirm_new_user/#{token}")
        |> assert_auth_page("Confirm your email")

      form = "form#confirm-form[action='/auth/user/confirm_new_user'][method='post']"
      assert count(doc, form) == 1
      assert count(doc, "#{form} input[type='hidden'][name='confirm'][value='#{token}']") == 1
      assert count(doc, "#{form} button[type='submit']") == 1
    end

    test "a link that does not work says so", %{conn: conn} do
      doc =
        conn
        |> from(41)
        |> get("/confirm_new_user/not-a-token")
        |> assert_auth_page("This link no longer works")

      assert count(doc, "form#confirm-form") == 0
      assert count(doc, "#auth-card a[href='/sign-in']") == 1
    end

    test "posting a link that does not work says so", %{conn: conn} do
      conn =
        conn |> from(42) |> post("/auth/user/confirm_new_user", %{"confirm" => "not-a-token"})

      assert redirected_to(conn) == "/sign-in"
      assert flash(conn, :error) =~ "already used or has expired"
    end
  end

  describe "GET /magic_link/:token" do
    test "explains and has one button", %{conn: conn} do
      token = magic_token(user_without_mail())

      doc = conn |> from(50) |> get("/magic_link/#{token}") |> assert_auth_page("Sign in")

      form = "form#magic-link-form[action='/auth/user/magic_link'][method='post']"
      assert count(doc, form) == 1
      assert count(doc, "#{form} input[type='hidden'][name='token'][value='#{token}']") == 1
      assert count(doc, "#{form} button[type='submit']") == 1
    end

    test "the button signs the user in, once", %{conn: conn} do
      token = magic_token(user_without_mail())

      conn = conn |> from(51) |> post("/auth/user/magic_link", %{"token" => token})
      assert redirected_to(conn) == "/"
      assert get_session(conn, :totp_verified) == true

      again = build_conn() |> from(51) |> post("/auth/user/magic_link", %{"token" => token})
      assert redirected_to(again) == "/sign-in/link"
      assert flash(again, :error) =~ "already used or has expired"

      doc =
        build_conn()
        |> from(51)
        |> get("/magic_link/#{token}")
        |> assert_auth_page("This link no longer works")

      assert count(doc, "form#magic-link-form") == 0
      assert count(doc, "#auth-card a[href='/sign-in/link']") == 1
    end

    test "a user with a second factor is asked for it", %{conn: conn} do
      token = magic_token(enable_totp(user_without_mail()))

      conn = conn |> from(52) |> post("/auth/user/magic_link", %{"token" => token})

      assert redirected_to(conn) == "/totp-verify"
      assert get_session(conn, :totp_verified) == false
    end

    test "a reset link is not accepted as a sign-in link", %{conn: conn} do
      token = reset_token(user_without_mail())

      doc =
        conn
        |> from(53)
        |> get("/magic_link/#{token}")
        |> assert_auth_page("This link no longer works")

      assert count(doc, "form#magic-link-form") == 0
    end
  end

  describe "sign-out" do
    test "GET /sign-out is a page with one button and does not end the session", %{conn: conn} do
      user = create_user()
      conn = conn |> log_in_user(user) |> from(60) |> get("/sign-out")
      doc = assert_auth_page(conn, "Sign out")

      assert text(doc, "#auth-lead") =~ to_string(user.email)

      form = "form#sign-out-form[action='/sign-out'][method='post']"
      assert count(doc, "#{form} input[type='hidden'][name='_method'][value='delete']") == 1
      assert count(doc, "#{form} button[type='submit']") == 1

      assert conn |> recycle() |> from(60) |> get("/nav") |> Map.fetch!(:status) == 200
    end

    test "GET /sign-out without a session leads to sign in", %{conn: conn} do
      conn = conn |> from(61) |> get("/sign-out")
      assert redirected_to(conn) == "/sign-in"
    end

    test "DELETE /sign-out ends the session and lands on sign in", %{conn: conn} do
      conn = conn |> log_in_user(create_user()) |> from(62) |> delete("/sign-out")

      assert redirected_to(conn) == "/sign-in"
      assert flash(conn, :info) == "You are signed out."

      after_sign_out = conn |> recycle() |> from(62) |> get("/nav")
      assert after_sign_out.status in [302, 401]
    end

    test "the sidebar signs out with a form that posts, labelled Sign out", %{conn: conn} do
      doc = conn |> log_in_user(create_user()) |> get("/security") |> doc()

      form = "#sidebar-sign-out[action='/sign-out'][method='post']"
      assert count(doc, form) == 1
      assert count(doc, "#{form} input[type='hidden'][name='_method'][value='delete']") == 1
      assert count(doc, "#{form} input[type='hidden'][name='_csrf_token']") == 1
      assert text(doc, "#{form} button[type='submit']") == "Sign out"
      assert count(doc, "a[href='/sign-out']") == 0
      refute text(doc, "body") =~ "Disconnect"
    end
  end

  describe "GET /totp-verify" do
    test "is in the same layout", %{conn: conn} do
      user = enable_totp(create_user())

      conn =
        conn
        |> Plug.Test.init_test_session(%{})
        |> AshAuthentication.Plug.Helpers.store_in_session(user)
        |> Plug.Conn.put_session(:totp_verified, false)
        |> get("/totp-verify")

      assert_auth_page(conn, "Two-factor authentication")
    end
  end
end

defmodule OpsCenterWeb.TotpControllerTest do
  @moduledoc """
  B-5392: the second factor is a plain controller page. Its forms post
  natively, so a password manager that submits before any JavaScript has run
  still signs the user in, and the code never travels in a URL.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias AshAuthentication.Plug.Helpers
  alias OpsCenter.Accounts.BackupCode
  alias OpsCenter.Accounts.TOTP

  defp totp_user do
    secret = NimbleTOTP.secret()

    user =
      create_user()
      |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: secret}, authorize?: false)
      |> Ash.update!()

    {user, secret}
  end

  # The session after the password step: the user is known, the second factor
  # is still owed.
  defp half_signed_in(conn, user, extra \\ %{}) do
    conn =
      conn
      |> Plug.Test.init_test_session(%{})
      |> Helpers.store_in_session(user)
      |> Plug.Conn.put_session(:totp_verified, false)

    Enum.reduce(extra, conn, fn {key, value}, conn -> Plug.Conn.put_session(conn, key, value) end)
  end

  defp code(secret, seconds_ago \\ 0) do
    NimbleTOTP.verification_code(secret, time: System.os_time(:second) - seconds_ago)
  end

  defp verified?(conn), do: Plug.Conn.get_session(conn, :totp_verified) == true

  defp doc(conn), do: conn |> html_response(conn.status) |> LazyHTML.from_document()

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  describe "the page" do
    test "has a native POST form for the code, with a CSRF field", %{conn: conn} do
      {user, _} = totp_user()
      conn = conn |> half_signed_in(user) |> get("/totp-verify")
      doc = doc(conn)

      assert conn.status == 200

      form = "form#totp-code-form[action='/totp-verify'][method='post']"
      assert count(doc, form) == 1
      assert count(doc, "#{form} input[type='hidden'][name='_csrf_token']") == 1

      assert count(doc, "#{form} input[name='code'][autocomplete='one-time-code'][autofocus]") ==
               1

      assert count(doc, "form[phx-submit]") == 0
    end

    test "has a native POST form for a backup code", %{conn: conn} do
      {user, _} = totp_user()
      doc = conn |> half_signed_in(user) |> get("/totp-verify") |> doc()

      form = "form#totp-backup-form[action='/totp-verify'][method='post']"
      assert count(doc, form) == 1
      assert count(doc, "#{form} input[type='hidden'][name='_csrf_token']") == 1
      assert count(doc, "#{form} input[name='backup_code']") == 1
    end

    test "signs out with a form, not a link to a confirmation page", %{conn: conn} do
      {user, _} = totp_user()
      doc = conn |> half_signed_in(user) |> get("/totp-verify") |> doc()

      form = "form[action='/sign-out'][method='post']"
      assert count(doc, "#{form} input[name='_method'][value='delete']") == 1
      assert count(doc, "#{form} input[name='_csrf_token']") == 1
    end

    test "a code in the query string verifies nothing", %{conn: conn} do
      {user, secret} = totp_user()
      conn = conn |> half_signed_in(user) |> get("/totp-verify?code=#{code(secret)}")

      assert conn.status == 200
      refute verified?(conn)
    end

    test "without a signed-in user goes to sign-in", %{conn: conn} do
      assert conn |> get("/totp-verify") |> redirected_to() == "/sign-in"
      assert conn |> post("/totp-verify", %{"code" => "000000"}) |> redirected_to() == "/sign-in"
    end

    test "a verified session that asks for no step-up goes home", %{conn: conn} do
      {user, _} = totp_user()
      assert conn |> log_in_user(user) |> get("/totp-verify") |> redirected_to() == "/"
    end

    test "a user without TOTP has nothing to verify", %{conn: conn} do
      conn = conn |> half_signed_in(create_user()) |> post("/totp-verify", %{"code" => "000000"})

      assert redirected_to(conn) == "/"
      refute verified?(conn)
      refute Plug.Conn.get_session(conn, :totp_verified_at)
    end
  end

  describe "a code" do
    test "that is correct verifies the session and returns to the parked page", %{conn: conn} do
      {user, secret} = totp_user()

      conn =
        conn
        |> half_signed_in(user, %{return_to: "/secrets"})
        |> post("/totp-verify", %{"code" => code(secret)})

      assert redirected_to(conn) == "/secrets"
      assert verified?(conn)
      assert_in_delta Plug.Conn.get_session(conn, :totp_verified_at), System.os_time(:second), 5
      refute Plug.Conn.get_session(conn, :return_to)
    end

    test "with no parked page goes home", %{conn: conn} do
      {user, secret} = totp_user()

      conn =
        conn |> half_signed_in(user) |> post("/totp-verify", %{"code" => " #{code(secret)} "})

      assert redirected_to(conn) == "/"
      assert verified?(conn)
    end

    test "from the previous 30 second window is accepted", %{conn: conn} do
      {user, secret} = totp_user()
      conn = conn |> half_signed_in(user) |> post("/totp-verify", %{"code" => code(secret, 30)})

      assert verified?(conn)
    end

    test "from two windows ago is refused", %{conn: conn} do
      {user, secret} = totp_user()
      conn = conn |> half_signed_in(user) |> post("/totp-verify", %{"code" => code(secret, 60)})

      assert conn.status == 422
      refute verified?(conn)
    end

    test "that is wrong renders the page again and does not verify", %{conn: conn} do
      {user, _} = totp_user()
      conn = conn |> half_signed_in(user) |> post("/totp-verify", %{"code" => "000000"})

      assert conn.status == 422
      assert count(doc(conn), "#totp-error") == 1
      assert count(doc(conn), "form#totp-code-form") == 1
      refute verified?(conn)
      refute Plug.Conn.get_session(conn, :totp_verified_at)
    end

    test "is refused after five wrong ones, even when correct", %{conn: conn} do
      {user, secret} = totp_user()

      for _ <- 1..5 do
        conn = conn |> half_signed_in(user) |> post("/totp-verify", %{"code" => "000000"})
        assert conn.status == 422
      end

      conn = conn |> half_signed_in(user) |> post("/totp-verify", %{"code" => code(secret)})

      assert conn.status == 429
      refute verified?(conn)

      conn =
        build_conn()
        |> half_signed_in(user)
        |> post("/totp-verify", %{"backup_code" => "whatever"})

      assert conn.status == 429
      refute verified?(conn)
    end
  end

  describe "a backup code" do
    test "works once", %{conn: conn} do
      {user, _} = totp_user()

      BackupCode.create_code!(%{user_id: user.id, code_hash: TOTP.hash_backup_code("abcd2345")},
        authorize?: false
      )

      first =
        conn |> half_signed_in(user) |> post("/totp-verify", %{"backup_code" => " ABCD2345 "})

      assert redirected_to(first) == "/"
      assert verified?(first)

      second =
        conn |> half_signed_in(user) |> post("/totp-verify", %{"backup_code" => "abcd2345"})

      assert second.status == 422
      refute verified?(second)
    end

    test "of another user is refused", %{conn: conn} do
      {user, _} = totp_user()
      {other, _} = totp_user()

      BackupCode.create_code!(%{user_id: other.id, code_hash: TOTP.hash_backup_code("abcd2345")},
        authorize?: false
      )

      conn = conn |> half_signed_in(user) |> post("/totp-verify", %{"backup_code" => "abcd2345"})

      assert conn.status == 422
      refute verified?(conn)
    end
  end

  # B-5393: step-up is a prompt on the page it happens on. This page is the
  # sign-in second factor only.
  describe "step-up parameters" do
    test "do not open the page for a verified session", %{conn: conn} do
      {user, _} = totp_user()
      conn = conn |> log_in_user(user) |> get("/totp-verify?step_up=1&return_to=/secrets")

      assert redirected_to(conn) == "/"
    end

    test "are not part of the form and return_to in a POST is ignored", %{conn: conn} do
      {user, secret} = totp_user()

      doc =
        conn |> half_signed_in(user) |> get("/totp-verify?step_up=1&return_to=/secrets") |> doc()

      assert count(doc, "input[name='step_up']") == 0
      assert count(doc, "input[name='return_to']") == 0

      conn =
        conn
        |> half_signed_in(user, %{return_to: "/missions"})
        |> post("/totp-verify", %{
          "code" => code(secret),
          "step_up" => "1",
          "return_to" => "/secrets"
        })

      assert redirected_to(conn) == "/missions"
    end

    test "a parked return_to that is not a local path is ignored at sign-in", %{conn: conn} do
      {user, secret} = totp_user()

      for bad <- ["https://evil.example/x", "//evil.example", "/\\evil.example"] do
        conn =
          build_conn()
          |> half_signed_in(user, %{return_to: bad})
          |> post("/totp-verify", %{"code" => code(secret)})

        assert redirected_to(conn) == "/", bad
      end

      _ = conn
    end
  end

  test "the proof callback is gone", %{conn: conn} do
    {user, _} = totp_user()
    proof = Phoenix.Token.sign(OpsCenterWeb.Endpoint, "totp_verify", %{user_id: user.id})

    conn = conn |> half_signed_in(user) |> get("/totp-callback?proof=#{proof}")

    assert conn.status == 404
    refute verified?(conn)
    refute Plug.Conn.get_session(conn, :totp_verified_at)
  end

  test "a used backup code stays used when the same code arrives twice at once" do
    {user, _} = totp_user()

    code =
      BackupCode.create_code!(%{user_id: user.id, code_hash: TOTP.hash_backup_code("abcd2345")},
        authorize?: false
      )

    assert {:ok, _} = BackupCode.use_code(code, authorize?: false)
    # The second request still holds the record it read before the first one
    # finished.
    assert {:error, _} = BackupCode.use_code(code, authorize?: false)
  end
end

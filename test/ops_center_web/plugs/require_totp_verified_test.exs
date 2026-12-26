defmodule OpsCenterWeb.Plugs.RequireTotpVerifiedTest do
  @moduledoc """
  B-4842: TOTP was enforced only by the LiveView `on_mount` hook. A session
  that had passed the password step but not the second factor
  (`totp_verified: false`) could still drive plain controller routes on the
  `:browser` pipeline — the OAuth consent flow (mint an API token) and the
  GitHub connect flow. The plug closes every non-LiveView browser route.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias AshAuthentication.Plug.Helpers

  defp totp_user do
    user = create_user()

    user
    |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: :crypto.strong_rand_bytes(20)}, authorize?: false)
    |> Ash.update!()
  end

  defp half_logged_in(conn, user) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> Helpers.store_in_session(user)
    |> Plug.Conn.put_session(:totp_verified, false)
  end

  test "OAuth consent is refused until the second factor is done", %{conn: conn} do
    conn =
      conn
      |> half_logged_in(totp_user())
      |> get(
        "/oauth/authorize?response_type=code&client_id=any&redirect_uri=x&code_challenge=c&code_challenge_method=S256"
      )

    assert redirected_to(conn) == "/totp-verify"
  end

  test "the GitHub connect flow is refused until the second factor is done", %{conn: conn} do
    conn = conn |> half_logged_in(totp_user()) |> get("/auth/github/start")
    assert redirected_to(conn) == "/totp-verify"
  end

  # B-5392: the second factor became a controller page; nothing else may open
  # for a half-authenticated session.
  for path <- ["/", "/missions", "/secrets", "/security", "/nav"] do
    test "#{path} is refused until the second factor is done", %{conn: conn} do
      conn = conn |> half_logged_in(totp_user()) |> get(unquote(path))
      assert redirected_to(conn) == "/totp-verify"
    end
  end

  test "posting a wrong code does not open anything", %{conn: conn} do
    user = totp_user()
    conn = conn |> half_logged_in(user) |> post("/totp-verify", %{"code" => "000000"})
    assert conn.status == 422

    conn = conn |> recycle() |> half_logged_in(user) |> get("/nav")
    assert redirected_to(conn) == "/totp-verify"
  end

  test "the TOTP verification page itself stays reachable", %{conn: conn} do
    conn = conn |> half_logged_in(totp_user()) |> get("/totp-verify")
    assert conn.status == 200
  end

  test "a fully verified session passes", %{conn: conn} do
    conn = conn |> log_in_user(totp_user()) |> get("/auth/github/start")
    refute conn.status in [301, 302] and redirected_to(conn) == "/totp-verify"
  end

  test "a user without TOTP is unaffected", %{conn: conn} do
    user = create_user()

    conn =
      conn
      |> Plug.Test.init_test_session(%{})
      |> Helpers.store_in_session(user)
      |> get("/auth/github/start")

    refute conn.status in [301, 302] and redirected_to(conn) == "/totp-verify"
  end
end

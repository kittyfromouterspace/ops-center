defmodule OpsCenterWeb.GitHubOAuthStateTest do
  @moduledoc """
  B-1458 (SEC-06): the GitHub OAuth callback consumes a one-time, session-bound,
  short-lived state before exchanging the code. GET callbacks are not covered
  by the browser CSRF form token — the state is the anti-CSRF boundary.

  The happy path calls GitHub and is exercised manually; these tests pin the
  refusal paths (missing / mismatched / expired state, non-admin), all of which
  must refuse BEFORE any code exchange.
  """
  use OpsCenterWeb.ConnCase

  alias OpsCenter.Factory

  defp admin_session_conn(conn) do
    admin = Factory.create!(:admin)
    log_in_user(conn, admin)
  end

  defp seed_state(conn, value, age_seconds) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session(:github_oauth_state, %{
      value: value,
      at: System.system_time(:second) - age_seconds
    })
  end

  defp flash_error(conn), do: Phoenix.Flash.get(conn.assigns.flash, :error)

  test "callback without a state is refused", %{conn: conn} do
    conn = admin_session_conn(conn)

    conn = get(conn, ~p"/auth/github/callback", %{"code" => "some-code"})

    assert redirected_to(conn) == "/settings"
    assert flash_error(conn) =~ "state mismatch"
  end

  test "callback with a mismatched state is refused", %{conn: conn} do
    conn =
      conn
      |> admin_session_conn()
      |> seed_state("legitimate-state-value", 0)

    conn =
      get(conn, ~p"/auth/github/callback", %{"code" => "some-code", "state" => "attacker-state"})

    assert redirected_to(conn) == "/settings"
    assert flash_error(conn) =~ "state mismatch"
  end

  test "an expired state is refused", %{conn: conn} do
    conn =
      conn
      |> admin_session_conn()
      |> seed_state("expired-state-value", 700)

    conn =
      get(conn, ~p"/auth/github/callback", %{
        "code" => "some-code",
        "state" => "expired-state-value"
      })

    assert redirected_to(conn) == "/settings"
    assert flash_error(conn) =~ "state mismatch"
  end

  test "an anonymous session is refused before state validation", %{conn: conn} do
    conn =
      conn
      |> Plug.Test.init_test_session(%{})
      |> get(~p"/auth/github/callback", %{"code" => "some-code", "state" => "anything"})

    assert redirected_to(conn) == "/sign-in"
  end
end

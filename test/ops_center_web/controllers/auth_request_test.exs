defmodule OpsCenterWeb.AuthRequestTest do
  @moduledoc """
  B-2193: request actions (password reset request, magic-link request) sign
  nobody in — AshAuthentication calls `success/4` with no user. That crashed
  on `user.id` (BadMapError, 2026-10-21 02:39–06:03) and the requester saw
  a 500. The answer must be the same whether the address exists or not.
  """
  use OpsCenterWeb.ConnCase

  # These routes sit behind `:rate_limited_auth` (10/min per `remote_ip`), and
  # every ConnCase test shares 127.0.0.1. With seed 532138 other auth tests had
  # spent that budget and these got 429 instead of the redirect. Each test gets
  # its own documentation address (RFC 5737), so its bucket is its own.
  for {path, n} <-
        Enum.with_index(["/auth/user/password/reset_request", "/auth/user/magic_link/request"], 1) do
    test "POST #{path} for an unknown address redirects with a neutral notice", %{conn: conn} do
      conn = %{conn | remote_ip: {198, 51, 100, unquote(n)}}
      conn = post(conn, unquote(path), %{"user" => %{"email" => "nobody@example.invalid"}})

      assert redirected_to(conn) == "/sign-in"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "If an account exists"
    end

    # B-5406: the reset request raised for an address that has an account.
    test "POST #{path} for an existing address answers like an unknown one", %{conn: conn} do
      user = create_user()

      answer = fn email, ip ->
        conn = post(%{conn | remote_ip: ip}, unquote(path), %{"user" => %{"email" => email}})
        {conn.status, redirected_to(conn), Phoenix.Flash.get(conn.assigns.flash, :info)}
      end

      known = answer.(to_string(user.email), {198, 51, 100, unquote(n) + 10})
      unknown = answer.("nobody@example.invalid", {198, 51, 100, unquote(n) + 20})

      assert {302, "/sign-in", "If an account exists" <> _} = known
      assert known == unknown
    end
  end
end

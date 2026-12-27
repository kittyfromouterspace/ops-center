defmodule OpsCenterWeb.DeactivatedUserAccessTest do
  @moduledoc """
  B-5399: every way in is closed for a deactivated user: the browser session
  (including a page that is open right now), API keys on /api and /mcp, and
  sign-in by password, magic link or password reset.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Swoosh.TestAssertions

  alias AshAuthentication.Info
  alias AshAuthentication.Strategy.MagicLink
  alias AshAuthentication.Strategy.Password
  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Accounts.User

  @password "Password123!"
  @new_password "another-password-456"

  # These routes share a rate limit bucket per remote address
  # (see OpsCenterWeb.AuthRequestTest).
  defp from(conn, n), do: %{conn | remote_ip: {198, 51, 100, 200 + n}}

  defp deactivate(user) do
    admin = create_admin(%{platform_role: :admin})
    User.deactivate!(user, actor: admin)
  end

  defp reload(user), do: Ash.get!(User, user.id, authorize?: false)

  defp flush_mail do
    receive do
      {:email, _} -> flush_mail()
    after
      0 -> :ok
    end
  end

  defp signed_in?(conn) do
    conn |> recycle() |> get("/nav") |> Map.fetch!(:status) == 200
  end

  describe "browser session" do
    test "a signed-in session stops working", %{conn: conn} do
      user = create_user()
      conn = log_in_user(conn, user)
      assert conn |> get("/nav") |> Map.fetch!(:status) == 200

      deactivate(user)

      refute conn |> get("/nav") |> Map.fetch!(:status) == 200
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, "/security")
    end

    test "a page that is open is closed", %{conn: conn} do
      user = create_user()
      {:ok, view, _html} = conn |> log_in_user(user) |> live("/security")

      deactivate(user)

      assert_redirect(view, "/sign-in")
    end
  end

  describe "API keys" do
    test "the key no longer works on /api or /mcp", %{conn: conn} do
      user = create_user()
      key = ApiKey.create!(user.id, %{label: "before"}, authorize?: false)
      plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)
      auth = fn conn -> put_req_header(conn, "authorization", "Bearer #{plaintext}") end

      assert conn |> auth.() |> get(~p"/api/v1/me") |> Map.fetch!(:status) == 200

      deactivate(user)

      assert conn |> auth.() |> get(~p"/api/v1/me") |> Map.fetch!(:status) == 401

      mcp =
        conn
        |> auth.()
        |> put_req_header("content-type", "application/json")
        |> post("/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})

      assert mcp.status == 401
    end

    test "a session token used as a bearer no longer works", %{conn: conn} do
      user = create_user()
      {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)
      auth = fn conn -> put_req_header(conn, "authorization", "Bearer #{token}") end
      assert conn |> auth.() |> get(~p"/api/v1/me") |> Map.fetch!(:status) == 200

      deactivate(user)

      assert conn |> auth.() |> get(~p"/api/v1/me") |> Map.fetch!(:status) == 401
    end
  end

  describe "sign-in" do
    test "the password no longer signs in", %{conn: conn} do
      user = create_user()
      deactivate(user)

      conn =
        conn
        |> from(1)
        |> post("/auth/user/password/sign_in", %{
          "user" => %{"email" => to_string(user.email), "password" => @password}
        })

      assert redirected_to(conn) == "/sign-in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "deactivated"
      refute signed_in?(conn)
    end

    test "a magic link no longer signs in", %{conn: conn} do
      user = create_user()
      deactivate(user)
      strategy = Info.strategy!(User, :magic_link)
      {:ok, token} = MagicLink.request_token_for(strategy, reload(user))

      conn = conn |> from(2) |> post("/auth/user/magic_link", %{"token" => token})

      assert redirected_to(conn) == "/sign-in"
      refute signed_in?(conn)
    end

    test "a reset link from before the deactivation no longer works", %{conn: conn} do
      user = create_user()
      {:ok, token} = Password.reset_token_for(Info.strategy!(User, :password), user)
      before = reload(user).hashed_password

      deactivate(user)

      conn = conn |> from(3) |> reset(token)

      # B-5407: a link that no longer works leads to the page for a new one.
      assert redirected_to(conn) == "/reset"
      refute signed_in?(conn)
      assert reload(user).hashed_password == before
    end

    test "a new reset link cannot change the password or sign in", %{conn: conn} do
      user = create_user()
      deactivate(user)
      before = reload(user).hashed_password
      {:ok, token} = Password.reset_token_for(Info.strategy!(User, :password), reload(user))

      conn = conn |> from(4) |> reset(token)

      assert redirected_to(conn) == "/sign-in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "deactivated"
      refute signed_in?(conn)
      assert reload(user).hashed_password == before
    end

    for {path, n} <-
          Enum.with_index(
            ["/auth/user/password/reset_request", "/auth/user/magic_link/request"],
            5
          ) do
      test "POST #{path} sends no mail, and answers as for any address", %{conn: conn} do
        user = create_user()
        deactivate(user)
        flush_mail()

        conn =
          conn
          |> from(unquote(n))
          |> post(unquote(path), %{"user" => %{"email" => to_string(user.email)}})

        assert redirected_to(conn) == "/sign-in"
        assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "If an account exists"
        refute_email_sent()
      end
    end
  end

  defp reset(conn, token) do
    post(conn, "/auth/user/password/reset", %{
      "user" => %{
        "reset_token" => token,
        "password" => @new_password,
        "password_confirmation" => @new_password
      }
    })
  end
end

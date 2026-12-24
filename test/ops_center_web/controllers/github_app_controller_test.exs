defmodule OpsCenterWeb.GitHubAppControllerTest do
  @moduledoc """
  B-5294: the GitHub App manifest flow. An admin starts it; the one-time,
  session-bound state guards the GET callback (the browser CSRF token does
  not cover it); an installation is only ever adopted when it is this app's.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.GitHubToken

  @stub __MODULE__.GitHub

  setup do
    previous = Application.fetch_env(:ops_center, :github_http_opts)
    Application.put_env(:ops_center, :github_http_opts, plug: {Req.Test, @stub}, retry: false)
    GitHubToken.reset_cache()

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:ops_center, :github_http_opts, v)
        :error -> Application.delete_env(:ops_center, :github_http_opts)
      end

      GitHubToken.reset_cache()
    end)

    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    {:ok, pem: pem}
  end

  defp admin(conn), do: log_in_user(conn, Factory.create!(:admin))

  defp with_state(conn, value, age \\ 0) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session(:github_app_state, %{
      value: value,
      at: System.system_time(:second) - age
    })
  end

  defp flash_error(conn), do: Phoenix.Flash.get(conn.assigns.flash, :error)

  defp stored(key) do
    case Secret.get_by_service_and_key("github", key, authorize?: false, not_found_error?: false) do
      {:ok, %{encrypted_value: enc}} when not is_nil(enc) -> OpsCenter.Vault.decrypt!(enc)
      _ -> nil
    end
  end

  describe "admin only" do
    test "every step refuses an anonymous session", %{conn: conn} do
      for path <- [
            "/auth/github/app/new",
            "/auth/github/app/created?code=c&state=s",
            "/auth/github/app/installed?installation_id=1"
          ] do
        conn = get(conn, path)
        assert redirected_to(conn) =~ "/sign-in"
      end
    end

    test "a non-admin is refused", %{conn: conn} do
      conn = conn |> log_in_user(Factory.create!(:user)) |> get("/auth/github/app/new")
      refute conn.status == 200
    end
  end

  describe "new" do
    test "posts the manifest to the org's new-app page, with a fresh state", %{conn: conn} do
      conn =
        conn
        |> admin()
        |> get("/auth/github/app/new", %{"org" => "acme-corp", "name" => "OpsCenter test"})

      html = html_response(conn, 200)

      assert html =~
               ~s(action="https://github.com/organizations/acme-corp/settings/apps/new?state=)

      assert html =~ ~s(name="manifest")
      assert html =~ "/auth/github/app/created"
      assert %{value: state} = get_session(conn, :github_app_state)
      assert html =~ state

      [csp] = get_resp_header(conn, "content-security-policy")
      assert csp =~ "form-action 'self' https://github.com"
      refute csp =~ "script-src 'self' 'unsafe-inline'"
    end

    test "a bad org is refused", %{conn: conn} do
      conn = conn |> admin() |> get("/auth/github/app/new", %{"org" => "../evil"})
      assert redirected_to(conn) == "/settings"
      assert flash_error(conn) =~ "organisation"
    end

    test "other pages keep form-action 'self'", %{conn: conn} do
      conn = conn |> admin() |> get("/auth/github/app/created")
      [csp] = get_resp_header(conn, "content-security-policy")
      refute csp =~ "github.com"
    end
  end

  describe "created" do
    test "a missing, mismatched or expired state is refused before any request", %{conn: conn} do
      Req.Test.stub(@stub, fn _ -> flunk("no request may be made") end)

      for {session_state, age, given} <- [
            {nil, 0, "x"},
            {"good", 0, "evil"},
            {"good", 700, "good"}
          ] do
        c = admin(conn)
        c = if session_state, do: with_state(c, session_state, age), else: c
        c = get(c, "/auth/github/app/created", %{"code" => "code1", "state" => given})
        assert redirected_to(c) == "/settings"
        assert flash_error(c) =~ "state"
      end

      assert stored("app_id") == nil
    end

    test "a valid state converts the code and goes on to install the app", %{conn: conn, pem: pem} do
      Req.Test.stub(@stub, fn conn ->
        conn
        |> Plug.Conn.put_status(201)
        |> Req.Test.json(%{
          "id" => 4242,
          "slug" => "opscenter-test",
          "client_id" => "Iv1.abc",
          "client_secret" => "cs",
          "webhook_secret" => "wh",
          "pem" => pem,
          "owner" => %{"login" => "acme-corp"}
        })
      end)

      conn =
        conn
        |> admin()
        |> with_state("good")
        |> get("/auth/github/app/created", %{"code" => "code1", "state" => "good"})

      assert redirected_to(conn) == "https://github.com/apps/opscenter-test/installations/new"
      assert get_session(conn, :github_app_state) == nil
      assert stored("app_id") == "4242"
    end
  end

  describe "installed" do
    test "adopts this app's installation", %{conn: conn, pem: pem} do
      for {k, v} <- [{"app_id", "4242"}, {"app_private_key", pem}, {"app_slug", "opscenter-test"}],
          do: :ok = Secret.set_secret("github", k, v, "test", authorize?: false)

      Req.Test.stub(@stub, fn conn ->
        Req.Test.json(conn, [
          %{"id" => 777, "app_id" => 4242, "account" => %{"login" => "acme-corp"}}
        ])
      end)

      conn =
        conn
        |> admin()
        |> get("/auth/github/app/installed", %{
          "installation_id" => "777",
          "setup_action" => "install"
        })

      assert redirected_to(conn) == "/settings"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "acme-corp"
      assert stored("app_installation_id") == "777"
    end

    test "an installation of another app is refused", %{conn: conn, pem: pem} do
      for {k, v} <- [{"app_id", "4242"}, {"app_private_key", pem}],
          do: :ok = Secret.set_secret("github", k, v, "test", authorize?: false)

      Req.Test.stub(
        @stub,
        &Req.Test.json(&1, [%{"id" => 777, "app_id" => 4242, "account" => %{"login" => "a"}}])
      )

      conn = conn |> admin() |> get("/auth/github/app/installed", %{"installation_id" => "31337"})
      assert redirected_to(conn) == "/settings"
      assert flash_error(conn) =~ "installation"
      assert stored("app_installation_id") == nil
    end
  end
end

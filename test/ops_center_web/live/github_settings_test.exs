defmodule OpsCenterWeb.GitHubSettingsTest do
  # B-5293: the GitHub tab says how OpsCenter reaches GitHub and whether GitHub
  # still accepts the credential, instead of "Connected" for any stored token.
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubToken

  @stub __MODULE__.GitHub

  setup do
    previous_http = Application.fetch_env(:ops_center, :github_http_opts)
    previous_report = Application.fetch_env(:ops_center, :github_token_report)
    Application.put_env(:ops_center, :github_http_opts, plug: {Req.Test, @stub}, retry: false)
    Application.put_env(:ops_center, :github_token_report, fn _ -> :ok end)
    GitHubToken.reset_cache()

    on_exit(fn ->
      restore(:github_http_opts, previous_http)
      restore(:github_token_report, previous_report)
      GitHubToken.reset_cache()
    end)

    # the LiveView runs in its own process
    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)
    :ok
  end

  defp restore(k, {:ok, v}), do: Application.put_env(:ops_center, k, v)
  defp restore(k, :error), do: Application.delete_env(:ops_center, k)

  defp github_tab(conn) do
    {:ok, view, _html} = conn |> log_in_user_confirmed(create_admin()) |> live("/settings")
    view |> element("button", "GITHUB") |> render_click()
  end

  @tag :capture_log
  test "a token GitHub refuses says to reconnect", %{conn: conn} do
    :ok = Secret.set_secret("github", "access_token", "gho_dead", "test", authorize?: false)
    :ok = Secret.set_secret("github", "username", "octo", "test", authorize?: false)
    Req.Test.stub(@stub, &(&1 |> Plug.Conn.put_status(401) |> Req.Test.json(%{})))

    html = github_tab(conn)

    assert html =~ "Connected as octo"
    assert html =~ "GitHub refuses the token"
  end

  test "app mode shows the GitHub App", %{conn: conn} do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    :ok = Secret.set_secret("github", "app_id", "4242", "test", authorize?: false)
    :ok = Secret.set_secret("github", "app_private_key", pem, "test", authorize?: false)
    :ok = Secret.set_secret("github", "app_installation_id", "777", "test", authorize?: false)

    Req.Test.stub(@stub, fn conn ->
      case conn.request_path do
        "/app/installations/777/access_tokens" ->
          expires = DateTime.utc_now() |> DateTime.shift(hour: 1) |> DateTime.to_iso8601()

          conn
          |> Plug.Conn.put_status(201)
          |> Req.Test.json(%{"token" => "ghs_x", "expires_at" => expires})

        "/installation/repositories" ->
          Req.Test.json(conn, %{"total_count" => 2, "repositories" => []})
      end
    end)

    html = github_tab(conn)
    assert html =~ "via GitHub App"
    refute html =~ "GitHub refuses the token"
  end

  describe "GitHub App setup (B-5294)" do
    test "without an app: the form to create one", %{conn: conn} do
      html = github_tab(conn)
      assert html =~ "Create GitHub App"
      assert html =~ ~s(action="/auth/github/app/new")
      assert html =~ ~s(name="org")
    end

    test "with an app: what it is, check installation, remove", %{conn: conn} do
      key = :public_key.generate_key({:rsa, 2048, 65_537})
      pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])

      for {k, v} <- [
            {"app_id", "4242"},
            {"app_private_key", pem},
            {"app_slug", "opscenter-test"},
            {"app_owner", "acme-corp"}
          ],
          do: :ok = Secret.set_secret("github", k, v, "test", authorize?: false)

      Req.Test.stub(
        @stub,
        &Req.Test.json(&1, [
          %{"id" => 777, "app_id" => 4242, "account" => %{"login" => "acme-corp"}}
        ])
      )

      {:ok, view, _} = conn |> log_in_user_confirmed(create_admin()) |> live("/settings")
      html = view |> element("button", "GITHUB") |> render_click()

      assert html =~ "opscenter-test"
      assert html =~ "not installed yet"
      refute html =~ "Create GitHub App"

      html = view |> element("button", "Check installation") |> render_click()
      assert html =~ "Installed on acme-corp"

      view |> element("button", "Remove GitHub App credentials") |> render_click()
      assert OpsCenter.Infrastructure.GitHubApp.info() == nil
    end
  end
end

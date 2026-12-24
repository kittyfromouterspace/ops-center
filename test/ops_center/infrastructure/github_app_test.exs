defmodule OpsCenter.Infrastructure.GitHubAppTest do
  @moduledoc """
  B-5294: registering OpsCenter's GitHub App from a manifest and adopting its
  installation, without anyone copying a secret by hand.
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubApp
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

  defp stored(key) do
    case Secret.get_by_service_and_key("github", key, authorize?: false, not_found_error?: false) do
      {:ok, %{encrypted_value: enc}} when not is_nil(enc) -> OpsCenter.Vault.decrypt!(enc)
      _ -> nil
    end
  end

  defp app!(pem) do
    for {k, v} <- [{"app_id", "4242"}, {"app_private_key", pem}, {"app_slug", "opscenter-test"}],
        do: :ok = Secret.set_secret("github", k, v, "test", authorize?: false)
  end

  describe "manifest/2" do
    test "a private app with least privilege, pointing back at this OpsCenter" do
      # without the Agents add-on (B-54 adds its permissions; see github_app_permissions_test)
      previous = Application.fetch_env(:ops_center, :coding_agent_url)
      Application.delete_env(:ops_center, :coding_agent_url)

      on_exit(fn ->
        with {:ok, v} <- previous, do: Application.put_env(:ops_center, :coding_agent_url, v)
      end)

      m = GitHubApp.manifest("https://ops.example.test", "OpsCenter example")

      assert m["name"] == "OpsCenter example"
      assert m["url"] == "https://ops.example.test"
      assert m["public"] == false
      assert m["redirect_url"] == "https://ops.example.test/auth/github/app/created"
      assert m["setup_url"] == "https://ops.example.test/auth/github/app/installed"

      assert m["hook_attributes"] == %{
               "url" => "https://ops.example.test/api/webhooks/github",
               "active" => true
             }

      assert m["default_events"] == ["push"]

      assert m["default_permissions"] == %{
               "contents" => "read",
               "metadata" => "read",
               "administration" => "write",
               "repository_hooks" => "write",
               "issues" => "write"
             }
    end

    test "the name is trimmed to GitHub's limit" do
      m = GitHubApp.manifest("https://ops.example.test", String.duplicate("x", 60))
      assert String.length(m["name"]) == 34
    end
  end

  describe "new_app_url/1" do
    test "an org or the signed-in user" do
      assert GitHubApp.new_app_url("acme-corp") ==
               {:ok, "https://github.com/organizations/acme-corp/settings/apps/new"}

      assert GitHubApp.new_app_url("") == {:ok, "https://github.com/settings/apps/new"}
      assert GitHubApp.new_app_url(nil) == {:ok, "https://github.com/settings/apps/new"}
    end

    test "anything that is not an org login is refused" do
      for bad <- ["../evil", "acme/corp", "a b", "-acme", String.duplicate("a", 40), "acme?x=1"],
          do: assert(GitHubApp.new_app_url(bad) == {:error, :bad_org})
    end
  end

  describe "convert/1" do
    test "stores the app's credentials and logs none of them", %{pem: pem} do
      Req.Test.stub(@stub, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/app-manifests/one-time-code/conversions"

        conn
        |> Plug.Conn.put_status(201)
        |> Req.Test.json(%{
          "id" => 4242,
          "slug" => "opscenter-example",
          "client_id" => "Iv1.abc",
          "client_secret" => "cs_secret_value",
          "webhook_secret" => "wh_secret_value",
          "pem" => pem,
          "owner" => %{"login" => "acme-corp"}
        })
      end)

      log =
        capture_log(fn ->
          assert {:ok, %{slug: "opscenter-example"}} = GitHubApp.convert("one-time-code")
        end)

      assert stored("app_id") == "4242"
      assert stored("app_slug") == "opscenter-example"
      assert stored("app_owner") == "acme-corp"
      assert stored("app_client_id") == "Iv1.abc"
      assert stored("app_client_secret") == "cs_secret_value"
      assert stored("app_webhook_secret") == "wh_secret_value"
      assert String.trim(stored("app_private_key")) == String.trim(pem)

      refute log =~ "cs_secret_value"
      refute log =~ "wh_secret_value"
      refute log =~ "PRIVATE KEY"
    end

    test "a code GitHub does not accept stores nothing" do
      Req.Test.stub(
        @stub,
        &(&1 |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"}))
      )

      assert GitHubApp.convert("stale") == {:error, {:http, 404}}
      assert stored("app_id") == nil
    end

    test "a malformed code is refused without a request" do
      assert GitHubApp.convert("../../user") == {:error, :bad_code}
    end
  end

  describe "adopt_installation/1" do
    setup %{pem: pem} do
      app!(pem)

      Req.Test.stub(@stub, fn conn ->
        assert ["Bearer " <> _jwt] = Plug.Conn.get_req_header(conn, "authorization")
        assert conn.request_path == "/app/installations"

        Req.Test.json(conn, [
          %{"id" => 777, "app_id" => 4242, "account" => %{"login" => "acme-corp"}}
        ])
      end)

      :ok
    end

    test "stores the installation GitHub names, when it is this app's" do
      assert {:ok, %{installation_id: "777", account: "acme-corp"}} =
               GitHubApp.adopt_installation("777")

      assert stored("app_installation_id") == "777"
      assert stored("app_account") == "acme-corp"
      assert GitHubToken.mode() == :app
    end

    test "an installation that is not this app's is refused" do
      assert GitHubApp.adopt_installation("999") == {:error, :unknown_installation}
      assert stored("app_installation_id") == nil
    end

    test "without an id, the only installation is taken" do
      assert {:ok, %{installation_id: "777"}} = GitHubApp.adopt_installation(nil)
    end

    test "nothing to adopt without an app" do
      {:ok, key} = Secret.get_by_service_and_key("github", "app_private_key", authorize?: false)
      Ash.destroy!(key, authorize?: false)
      assert GitHubApp.adopt_installation(nil) == {:error, :no_app}
    end
  end

  describe "info/0 and remove/0" do
    test "info shows what is public, remove forgets every app credential", %{pem: pem} do
      app!(pem)
      :ok = Secret.set_secret("github", "app_installation_id", "777", "test", authorize?: false)
      :ok = Secret.set_secret("github", "app_account", "acme-corp", "test", authorize?: false)
      :ok = Secret.set_secret("github", "access_token", "gho_user", "test", authorize?: false)

      assert GitHubApp.info() == %{
               slug: "opscenter-test",
               owner: nil,
               account: "acme-corp",
               installed?: true
             }

      assert :ok = GitHubApp.remove()
      assert stored("app_id") == nil
      assert stored("app_private_key") == nil
      assert stored("app_installation_id") == nil
      assert stored("access_token") == "gho_user"
      assert GitHubApp.info() == nil
    end
  end
end

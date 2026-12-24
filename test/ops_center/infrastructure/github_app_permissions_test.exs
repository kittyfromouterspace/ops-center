defmodule OpsCenter.Infrastructure.GitHubAppPermissionsTest do
  @moduledoc """
  B-54: the GitHub App asks for what the Agents add-on needs, and Settings
  can tell an existing App's owner what is still missing.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubApp
  alias OpsCenter.Infrastructure.GitHubToken

  @stub __MODULE__.GitHub
  @base %{
    "contents" => "read",
    "metadata" => "read",
    "administration" => "write",
    "repository_hooks" => "write",
    "issues" => "write"
  }
  @agents %{
    "contents" => "write",
    "pull_requests" => "write",
    "statuses" => "write",
    "checks" => "read"
  }

  setup do
    previous =
      for k <- [:github_http_opts, :coding_agent_url],
          into: %{},
          do: {k, Application.fetch_env(:ops_center, k)}

    Application.put_env(:ops_center, :github_http_opts, plug: {Req.Test, @stub}, retry: false)
    Application.delete_env(:ops_center, :coding_agent_url)
    GitHubToken.reset_cache()

    on_exit(fn ->
      for {k, v} <- previous do
        case v do
          {:ok, v} -> Application.put_env(:ops_center, k, v)
          :error -> Application.delete_env(:ops_center, k)
        end
      end

      GitHubToken.reset_cache()
    end)

    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])

    for {k, v} <- [
          {"app_id", "4242"},
          {"app_private_key", pem},
          {"app_slug", "opscenter-test"},
          {"app_installation_id", "777"},
          {"app_account", "Acme"}
        ],
        do: :ok = Secret.set_secret("github", k, v, "test", authorize?: false)

    :ok
  end

  defp agents_on, do: Application.put_env(:ops_center, :coding_agent_url, "http://agents.test")

  defp github(app_perms, inst_perms, owner_type \\ "Organization") do
    Req.Test.stub(@stub, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/app"} ->
          Req.Test.json(conn, %{
            "slug" => "opscenter-test",
            "owner" => %{"login" => "Acme", "type" => owner_type},
            "permissions" => app_perms
          })

        {"GET", "/app/installations/777"} ->
          Req.Test.json(conn, %{
            "id" => 777,
            "account" => %{"login" => "Acme"},
            "html_url" => "https://github.com/organizations/Acme/settings/installations/777",
            "permissions" => inst_perms
          })
      end
    end)
  end

  describe "permissions/0 and the manifest" do
    test "without the Agents add-on: exactly today's least-privilege set" do
      assert GitHubApp.permissions() == @base
      assert GitHubApp.manifest("https://ops.example.test", "x")["default_permissions"] == @base
    end

    test "with the Agents add-on: contents, pull requests, statuses at write; checks at read" do
      agents_on()
      assert GitHubApp.permissions() == Map.merge(@base, @agents)

      assert GitHubApp.manifest("https://ops.example.test", "x")["default_permissions"] ==
               Map.merge(@base, @agents)
    end
  end

  describe "permission_status/0" do
    test "everything granted is :ok, and more than wanted counts as granted" do
      agents_on()

      all =
        @base |> Map.merge(@agents) |> Map.put("issues", "write") |> Map.put("checks", "write")

      github(all, all)

      assert GitHubApp.permission_status() == :ok
    end

    test "the App doesn't ask yet: the owner updates it on GitHub (organisation-owned)" do
      agents_on()
      github(@base, @base)

      assert {:update_app, missing, url} = GitHubApp.permission_status()

      assert missing == [
               {"checks", "read"},
               {"contents", "write"},
               {"pull_requests", "write"},
               {"statuses", "write"}
             ]

      assert url ==
               "https://github.com/organizations/Acme/settings/apps/opscenter-test/permissions"
    end

    test "a user-owned App's permissions page" do
      agents_on()
      github(@base, @base, "User")

      assert {:update_app, _, "https://github.com/settings/apps/opscenter-test/permissions"} =
               GitHubApp.permission_status()
    end

    test "the App asks but the installation hasn't accepted" do
      agents_on()
      github(Map.merge(@base, @agents), @base)

      assert {:accept,
              [
                {"checks", "read"},
                {"contents", "write"},
                {"pull_requests", "write"},
                {"statuses", "write"}
              ], "https://github.com/organizations/Acme/settings/installations/777"} =
               GitHubApp.permission_status()
    end

    test "without the add-on nothing extra is wanted" do
      github(@base, @base)
      assert GitHubApp.permission_status() == :ok
    end

    test "GitHub unreachable is an error, not a verdict" do
      agents_on()
      Req.Test.stub(@stub, &Plug.Conn.send_resp(&1, 503, ""))

      assert {:error, {:http, 503}} = GitHubApp.permission_status()
    end
  end

  describe "covers?/2" do
    test "none < read < write" do
      assert GitHubApp.covers?("write", "read")
      assert GitHubApp.covers?("read", "read")
      refute GitHubApp.covers?("read", "write")
      refute GitHubApp.covers?(nil, "read")
    end
  end
end

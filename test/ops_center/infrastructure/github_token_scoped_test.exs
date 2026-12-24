defmodule OpsCenter.Infrastructure.GitHubTokenScopedTest do
  @moduledoc """
  B-54: a token for one repository and only the permissions asked for,
  minted from OpsCenter's GitHub App for the Agents add-on. GitHub enforces
  the narrowing (`repositories` + `permissions` on `access_tokens`), so the
  token can't do more even if it leaks.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.GitHubToken

  @stub __MODULE__.GitHub

  setup do
    previous_http = Application.fetch_env(:ops_center, :github_http_opts)
    Application.put_env(:ops_center, :github_http_opts, plug: {Req.Test, @stub}, retry: false)
    GitHubToken.reset_cache()

    on_exit(fn ->
      case previous_http do
        {:ok, v} -> Application.put_env(:ops_center, :github_http_opts, v)
        :error -> Application.delete_env(:ops_center, :github_http_opts)
      end

      GitHubToken.reset_cache()
    end)

    key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
    {:ok, pem: pem}
  end

  defp put!(key, value), do: :ok = Secret.set_secret("github", key, value, "test", authorize?: false)

  defp app!(pem) do
    put!("app_id", "4242")
    put!("app_private_key", pem)
    put!("app_installation_id", "777")
    put!("app_account", "Acme")
    managed!()
  end

  # Only repos OpsCenter manages (a project's repo) may get a token.
  defp managed! do
    for {slug, repo} <- [
          {"widgets", "git@github.com:acme/widgets.git"},
          {"gadgets", "https://github.com/Acme/gadgets"}
        ],
        do:
          Factory.create!(:project, %{
            slug: "gh-#{slug}-#{System.unique_integer([:positive])}",
            repo: repo
          })
  end

  defp stub_mint do
    test_pid = self()
    {:ok, n} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(@stub, fn
      %{method: "GET", request_path: "/app/installations/777"} = conn ->
        Req.Test.json(conn, %{"permissions" => granted()})

      conn ->
        mint_reply(conn, test_pid, n)
    end)
  end

  defp granted,
    do:
      Process.get(:granted, %{
        "contents" => "write",
        "pull_requests" => "write",
        "statuses" => "write",
        "metadata" => "read"
      })

  defp mint_reply(conn, test_pid, n) do
    (fn ->
       {:ok, body, conn} = Plug.Conn.read_body(conn)
       send(test_pid, {:mint, conn.request_path, Jason.decode!(body)})
       i = Agent.get_and_update(n, &{&1 + 1, &1 + 1})
       at = DateTime.utc_now() |> DateTime.shift(hour: 1) |> DateTime.to_iso8601()

       conn
       |> Plug.Conn.put_status(201)
       |> Req.Test.json(%{"token" => "ghs_scoped_#{i}", "expires_at" => at})
     end).()
  end

  test "the mint names the one repository and only the asked permissions", %{pem: pem} do
    app!(pem)
    stub_mint()

    assert {:ok, %{token: "ghs_scoped_1", expires_at: %DateTime{}}} =
             GitHubToken.scoped("acme/widgets", %{"statuses" => "write", "contents" => "read"})

    assert_received {:mint, "/app/installations/777/access_tokens", body}

    assert body == %{
             "repositories" => ["widgets"],
             "permissions" => %{"statuses" => "write", "contents" => "read"}
           }
  end

  test "a repository outside the installation's account is refused before GitHub", %{pem: pem} do
    app!(pem)
    stub_mint()

    assert {:error, :repo_not_in_installation} =
             GitHubToken.scoped("other/widgets", %{"statuses" => "write"})

    refute_received {:mint, _, _}
  end

  test "only allowlisted permissions at read or write, and at least one", %{pem: pem} do
    app!(pem)
    stub_mint()

    assert {:error, {:permission_not_allowed, "administration"}} =
             GitHubToken.scoped("acme/widgets", %{"administration" => "write"})

    assert {:error, {:bad_permission_level, "statuses"}} =
             GitHubToken.scoped("acme/widgets", %{"statuses" => "admin"})

    assert {:error, :no_permissions} = GitHubToken.scoped("acme/widgets", %{})
    assert {:error, :bad_repo} = GitHubToken.scoped("widgets", %{"statuses" => "write"})
    assert {:error, :bad_repo} = GitHubToken.scoped("acme/../x", %{"statuses" => "write"})
    refute_received {:mint, _, _}
  end

  test "a repository in the installation that no project uses is refused", %{pem: pem} do
    app!(pem)
    stub_mint()

    assert {:error, :repo_not_managed} =
             GitHubToken.scoped("acme/payroll", %{"contents" => "read"})

    refute_received {:mint, _, _}
  end

  test "checks is read-only for the add-on (check runs for merge evidence)", %{pem: pem} do
    app!(pem)
    Process.put(:granted, %{"checks" => "read", "metadata" => "read"})
    stub_mint()

    assert {:ok, _} = GitHubToken.scoped("acme/widgets", %{"checks" => "read"})

    assert {:error, {:bad_permission_level, "checks"}} =
             GitHubToken.scoped("acme/widgets", %{"checks" => "write"})
  end

  test "metadata is read-only at GitHub, so a write is refused here", %{pem: pem} do
    app!(pem)
    stub_mint()

    assert {:error, {:bad_permission_level, "metadata"}} =
             GitHubToken.scoped("acme/widgets", %{"metadata" => "write"})

    assert {:ok, _} = GitHubToken.scoped("acme/widgets", %{"metadata" => "read"})
  end

  test "a non-string permission level is a bad level, not a crash", %{pem: pem} do
    app!(pem)
    stub_mint()

    assert {:error, {:bad_permission_level, "contents"}} =
             GitHubToken.scoped("acme/widgets", %{"contents" => %{"a" => 1}})
  end

  test "a permission the installation hasn't granted is named, and nothing is minted", %{pem: pem} do
    app!(pem)
    Process.put(:granted, %{"contents" => "read", "metadata" => "read"})
    stub_mint()

    assert {:error, {:permission_not_granted, "statuses"}} =
             GitHubToken.scoped("acme/widgets", %{"statuses" => "write"})

    refute_received {:mint, _, _}
    assert {:ok, _} = GitHubToken.scoped("acme/widgets", %{"contents" => "read"})
  end

  test "OAuth mode can't narrow a token, so it refuses" do
    put!("access_token", "gho_user")
    assert {:error, :not_app_mode} = GitHubToken.scoped("acme/widgets", %{"statuses" => "write"})
  end

  test "an app without a recorded account refuses", %{pem: pem} do
    put!("app_id", "4242")
    put!("app_private_key", pem)
    put!("app_installation_id", "777")

    assert {:error, :installation_account_unknown} =
             GitHubToken.scoped("acme/widgets", %{"statuses" => "write"})
  end

  test "a scoped token is cached per repository and permission set", %{pem: pem} do
    app!(pem)
    stub_mint()

    assert {:ok, %{token: "ghs_scoped_1"}} =
             GitHubToken.scoped("acme/widgets", %{"statuses" => "write"})

    assert {:ok, %{token: "ghs_scoped_1"}} =
             GitHubToken.scoped("Acme/widgets", %{"statuses" => "write"})

    assert {:ok, %{token: "ghs_scoped_2"}} =
             GitHubToken.scoped("acme/widgets", %{"contents" => "write"})

    assert {:ok, %{token: "ghs_scoped_3"}} =
             GitHubToken.scoped("acme/gadgets", %{"statuses" => "write"})
  end
end

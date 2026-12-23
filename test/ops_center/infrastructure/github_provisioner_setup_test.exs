defmodule OpsCenter.Infrastructure.GitHubProvisionerSetupTest do
  @moduledoc """
  B-24: GitHub setup for an existing project, through the connected account.
  The deploy key and the push webhook are created once and kept on a re-run;
  a rotation keeps the previous key until it is pruned; keys added by hand are
  reported, never removed.

  GitHub is a stub that keeps state (keys, hooks, every request), so a second
  run sees what the first one did.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.GitHubClient
  alias OpsCenter.Infrastructure.GitHubProvisioner

  require Ash.Query

  @stub __MODULE__.GitHub

  setup do
    previous = Application.fetch_env(:ops_center, :github_http_opts)
    Application.put_env(:ops_center, :github_http_opts, plug: {Req.Test, @stub}, retry: false)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:ops_center, :github_http_opts, v)
        :error -> Application.delete_env(:ops_center, :github_http_opts)
      end
    end)

    {:ok, gh} = Agent.start_link(fn -> %{keys: [], hooks: [], requests: [], next_id: 100} end)
    Req.Test.stub(@stub, &github(&1, gh))

    project = Factory.create!(:project, %{repo: "git@github.com:acme/web-app.git"})
    {:ok, gh: gh, project: project}
  end

  defp connect! do
    :ok = Secret.set_secret("github", "access_token", "gho_test_token", "test", authorize?: false)
  end

  # ── the stub ───────────────────────────────────────────────────────────────

  defp github(conn, gh) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = if raw == "", do: nil, else: Jason.decode!(raw)
    path = conn.request_path
    Agent.update(gh, &%{&1 | requests: &1.requests ++ [{conn.method, path, body}]})

    case {conn.method, String.split(path, "/", trim: true)} do
      {"GET", ["repos", "acme", "web-app", "keys"]} ->
        Req.Test.json(conn, state(gh).keys)

      {"POST", ["repos", "acme", "web-app", "keys"]} ->
        key = %{
          "id" => next_id(gh),
          "title" => body["title"],
          "read_only" => body["read_only"],
          "key" => body["key"]
        }

        Agent.update(gh, &%{&1 | keys: &1.keys ++ [key]})
        conn |> Plug.Conn.put_status(201) |> Req.Test.json(key)

      {"DELETE", ["repos", "acme", "web-app", "keys", id]} ->
        Agent.update(gh, fn s ->
          %{s | keys: Enum.reject(s.keys, &(to_string(&1["id"]) == id))}
        end)

        Plug.Conn.send_resp(conn, 204, "")

      {"GET", ["repos", "acme", "web-app", "hooks"]} ->
        Req.Test.json(conn, state(gh).hooks)

      {"POST", ["repos", "acme", "web-app", "hooks"]} ->
        hook = %{
          "id" => next_id(gh),
          "events" => body["events"],
          "config" => body["config"],
          "active" => body["active"]
        }

        Agent.update(gh, &%{&1 | hooks: &1.hooks ++ [hook]})
        conn |> Plug.Conn.put_status(201) |> Req.Test.json(hook)

      {"PATCH", ["repos", "acme", "web-app", "hooks", id]} ->
        Agent.update(gh, fn s ->
          %{
            s
            | hooks:
                Enum.map(
                  s.hooks,
                  &if(to_string(&1["id"]) == id, do: Map.merge(&1, body), else: &1)
                )
          }
        end)

        Req.Test.json(conn, Enum.find(state(gh).hooks, &(to_string(&1["id"]) == id)))

      _ ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "Not Found"})
    end
  end

  defp state(gh), do: Agent.get(gh, & &1)

  defp next_id(gh), do: Agent.get_and_update(gh, &{&1.next_id, %{&1 | next_id: &1.next_id + 1}})

  defp writes(gh), do: Enum.reject(state(gh).requests, fn {m, _, _} -> m == "GET" end)

  defp secret(service, key) do
    case Secret.get_by_service_and_key(service, key, authorize?: false, not_found_error?: false) do
      {:ok, %{encrypted_value: e}} when not is_nil(e) -> OpsCenter.Vault.decrypt!(e)
      _ -> nil
    end
  end

  defp webhook_url do
    host =
      Application.get_env(:ops_center, OpsCenterWeb.Endpoint)[:url][:host] ||
        OpsCenter.Site.public_host()

    "https://#{host}/api/webhooks/github"
  end

  # ── owner_repo ─────────────────────────────────────────────────────────────

  test "owner_repo/1 reads every github.com URL form and refuses other hosts" do
    for url <- [
          "git@github.com:acme/web-app.git",
          "git@github.com:acme/web-app",
          "ssh://git@github.com/acme/web-app.git",
          "https://github.com/acme/web-app",
          "https://github.com/acme/web-app.git",
          "https://github.com/acme/web-app/"
        ] do
      assert GitHubClient.owner_repo(url) == {:ok, "acme/web-app"}, url
    end

    for url <- [
          "git@gitlab.com:acme/app.git",
          "https://example.com/acme/app",
          "acme/app",
          "",
          nil
        ] do
      assert GitHubClient.owner_repo(url) == :error, inspect(url)
    end
  end

  # ── setup ──────────────────────────────────────────────────────────────────

  test "without a GitHub connection nothing is sent", %{gh: gh, project: project} do
    assert GitHubProvisioner.setup(project) == {:error, :github_not_connected}
    assert state(gh).requests == []
  end

  test "a repo outside github.com is refused before any request", %{gh: gh} do
    connect!()
    other = Factory.create!(:project, %{repo: "git@gitlab.com:acme/app.git"})

    assert GitHubProvisioner.setup(other) ==
             {:error, {:not_github, "git@gitlab.com:acme/app.git"}}

    assert state(gh).requests == []
  end

  test "first run: a read-only key and a push hook, both stored, and the build agent bound", %{
    gh: gh,
    project: project
  } do
    connect!()

    assert {:ok, result} = GitHubProvisioner.setup(project)
    assert {:created, key_id} = result.deploy_key
    assert {:created, hook_id} = result.webhook

    [key] = state(gh).keys
    assert key["id"] == key_id
    assert key["title"] == "OpsCenter deploy (#{project.slug})"
    assert key["read_only"] == true
    assert String.starts_with?(key["key"], "ssh-ed25519 ")

    [hook] = state(gh).hooks
    assert hook["id"] == hook_id
    assert hook["events"] == ["push"]
    assert hook["config"]["url"] == webhook_url()
    assert hook["config"]["secret"] == secret(project.slug, "github_webhook_secret")

    assert secret(project.slug, "deploy_ssh_key") =~ "PRIVATE KEY"
    assert secret(project.slug, "github_deploy_key_id") == to_string(key_id)
    assert secret(project.slug, "github_webhook_id") == to_string(hook_id)

    env = "DEPLOY_KEY_" <> String.upcase(project.slug)

    assert [%{secret_service: service, secret_key: "deploy_ssh_key", via: :bundle}] =
             ContainerBinding
             |> Ash.Query.filter(project_slug == "build_agent" and env_var_name == ^env)
             |> Ash.read!(authorize?: false)

    assert service == project.slug

    for {_m, path, _} <- state(gh).requests,
        do: assert(String.starts_with?(path, "/repos/acme/web-app/"))
  end

  test "a second run changes nothing on GitHub or in the vault", %{gh: gh, project: project} do
    connect!()
    {:ok, _} = GitHubProvisioner.setup(project)
    writes_before = writes(gh)
    key_before = secret(project.slug, "deploy_ssh_key")
    hook_secret_before = secret(project.slug, "github_webhook_secret")

    assert {:ok, result} = GitHubProvisioner.setup(project)
    assert {:kept, _} = result.deploy_key
    assert {:kept, _} = result.webhook
    assert writes(gh) == writes_before
    assert secret(project.slug, "deploy_ssh_key") == key_before
    assert secret(project.slug, "github_webhook_secret") == hook_secret_before
  end

  test "an existing hook for our URL without a stored secret gets a new secret, not a duplicate",
       %{
         gh: gh,
         project: project
       } do
    connect!()

    Agent.update(gh, fn s ->
      %{
        s
        | hooks: [
            %{
              "id" => 7,
              "events" => ["push"],
              "active" => true,
              "config" => %{"url" => webhook_url()}
            }
          ]
      }
    end)

    assert {:ok, result} = GitHubProvisioner.setup(project)
    assert {:updated, 7} = result.webhook
    assert [hook] = state(gh).hooks
    assert hook["config"]["secret"] == secret(project.slug, "github_webhook_secret")
    assert hook["config"]["url"] == webhook_url()
    assert secret(project.slug, "github_webhook_id") == "7"
  end

  test "rotate_key adds a key and keeps the old one; prune_previous removes it but never a manual key",
       %{
         gh: gh,
         project: project
       } do
    connect!()

    Agent.update(
      gh,
      &%{&1 | keys: [%{"id" => 1, "title" => "manual build key", "read_only" => true}]}
    )

    {:ok, first} = GitHubProvisioner.setup(project)
    {:created, old_id} = first.deploy_key
    assert [%{id: 1, title: "manual build key"}] = first.other_keys

    assert {:ok, rotated} = GitHubProvisioner.setup(project, rotate_key: true)
    assert {:created, new_id} = rotated.deploy_key
    assert new_id != old_id
    assert rotated.previous_keys == [old_id]
    assert secret(project.slug, "github_deploy_key_id") == to_string(new_id)
    assert state(gh).keys |> Enum.map(& &1["id"]) |> Enum.sort() == Enum.sort([1, old_id, new_id])

    assert {:ok, pruned} = GitHubProvisioner.setup(project, prune_previous: true)
    assert {:kept, ^new_id} = pruned.deploy_key
    assert pruned.removed_keys == [old_id]
    assert state(gh).keys |> Enum.map(& &1["id"]) |> Enum.sort() == Enum.sort([1, new_id])
  end

  test "without a stored key, same-title keys are orphans and are replaced", %{
    gh: gh,
    project: project
  } do
    connect!()
    title = "OpsCenter deploy (#{project.slug})"
    Agent.update(gh, &%{&1 | keys: [%{"id" => 5, "title" => title, "read_only" => true}]})

    assert {:ok, result} = GitHubProvisioner.setup(project)
    assert {:created, new_id} = result.deploy_key
    assert result.removed_keys == [5]
    assert Enum.map(state(gh).keys, & &1["id"]) == [new_id]
  end

  test "webhook: false leaves hooks alone", %{gh: gh, project: project} do
    connect!()
    assert {:ok, result} = GitHubProvisioner.setup(project, webhook: false)
    assert result.webhook == :skipped
    assert state(gh).hooks == []
    refute Enum.any?(state(gh).requests, fn {_, path, _} -> String.contains?(path, "/hooks") end)
  end

  test "provision/1 (first provisioning) goes through setup and keeps its return shape", %{
    project: project
  } do
    connect!()

    assert {:ok, %{deploy_key_id: key_id, webhook_id: hook_id}} =
             GitHubProvisioner.provision(project)

    assert is_integer(key_id) and key_id > 0
    assert is_integer(hook_id) and hook_id > 0
  end
end

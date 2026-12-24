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

      {"DELETE", ["repos", "acme", "web-app", "hooks", id]} ->
        Agent.update(gh, fn s ->
          %{s | hooks: Enum.reject(s.hooks, &(to_string(&1["id"]) == id))}
        end)

        Plug.Conn.send_resp(conn, 204, "")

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

  describe "with the GitHub App delivering pushes (B-5295)" do
    setup do
      :ok = Secret.set_secret("github", "app_webhook_secret", "app-wh", "test", authorize?: false)
      :ok = Secret.set_secret("github", "app_installation_id", "777", "test", authorize?: false)
      :ok
    end

    test "no per-repo hook is made, and the result says so", %{gh: gh, project: project} do
      connect!()
      assert {:ok, result} = GitHubProvisioner.setup(project)
      assert result.webhook == :app

      refute Enum.any?(state(gh).requests, fn {_, path, _} -> String.contains?(path, "/hooks") end)
    end

    test "webhook: true still makes one", %{gh: gh, project: project} do
      connect!()
      assert {:ok, %{webhook: {:created, _}}} = GitHubProvisioner.setup(project, webhook: true)

      assert Enum.any?(state(gh).requests, fn {m, path, _} ->
               m == "POST" and String.ends_with?(path, "/hooks")
             end)
    end
  end

  test "a failed vault write is an error, and the next run recovers", %{gh: gh, project: project} do
    connect!()
    failing = fn _svc, _key, _val, _desc, _opts -> {:error, :vault_down} end

    assert {:error, {:store_secrets, :vault_down}} =
             GitHubProvisioner.setup(project, store_fun: failing)

    # the key reached GitHub but not the vault: the next run treats it as an orphan
    [%{"id" => orphan}] = state(gh).keys
    assert {:ok, result} = GitHubProvisioner.setup(project)
    assert {:created, new_id} = result.deploy_key
    assert result.removed_keys == [orphan]
    assert Enum.map(state(gh).keys, & &1["id"]) == [new_id]
  end

  test "a failed vault write after a hook update is an error, not 'updated'", %{
    gh: gh,
    project: project
  } do
    connect!()
    {:ok, _} = GitHubProvisioner.setup(project)
    real = &Secret.set_secret/5

    only_hook_fails = fn svc, key, val, desc, opts ->
      if key == "github_webhook_secret",
        do: {:error, :vault_down},
        else: real.(svc, key, val, desc, opts)
    end

    assert {:error, {:store_secrets, :vault_down}} =
             GitHubProvisioner.setup(project, rotate_key: true, store_fun: only_hook_fails)

    # a plain re-run cannot tell, so a rotation is how to recover; it lines both up again
    assert {:ok, _} = GitHubProvisioner.setup(project, rotate_key: true)
    [hook] = state(gh).hooks
    assert hook["config"]["secret"] == secret(project.slug, "github_webhook_secret")
  end

  test "rotate_key with prune_previous is refused (the build agent needs the new key first)", %{
    gh: gh,
    project: project
  } do
    connect!()

    assert GitHubProvisioner.setup(project, rotate_key: true, prune_previous: true) ==
             {:error, :rotate_and_prune}

    assert state(gh).requests == []
  end

  test "an inactive kept hook, or one without push, is updated", %{gh: gh, project: project} do
    connect!()
    {:ok, _} = GitHubProvisioner.setup(project)

    Agent.update(gh, fn s ->
      %{s | hooks: Enum.map(s.hooks, &Map.put(&1, "active", false))}
    end)

    assert {:ok, result} = GitHubProvisioner.setup(project)
    assert {:updated, _} = result.webhook
    assert [%{"active" => true, "events" => ["push"]}] = state(gh).hooks
  end

  test "duplicate hooks for our URL are reported, and removed with prune_previous", %{
    gh: gh,
    project: project
  } do
    connect!()
    {:ok, first} = GitHubProvisioner.setup(project)
    {:created, kept} = first.webhook

    dup = %{
      "id" => 900,
      "events" => ["push"],
      "active" => true,
      "config" => %{"url" => webhook_url()}
    }

    Agent.update(gh, &%{&1 | hooks: &1.hooks ++ [dup]})

    assert {:ok, r} = GitHubProvisioner.setup(project)
    assert {:kept, ^kept} = r.webhook
    assert r.duplicate_hooks == [900]

    assert {:ok, r2} = GitHubProvisioner.setup(project, prune_previous: true)
    assert r2.duplicate_hooks == []
    assert r2.removed_hooks == [900]
    assert Enum.map(state(gh).hooks, & &1["id"]) == [kept]
  end

  test "with duplicates, the hook holding the stored secret is kept, not GitHub's first", %{
    gh: gh,
    project: project
  } do
    connect!()
    {:ok, first} = GitHubProvisioner.setup(project)
    {:created, stored} = first.webhook

    stale = %{
      "id" => 50,
      "events" => ["push"],
      "active" => true,
      "config" => %{"url" => webhook_url()}
    }

    # GitHub lists the stale hook first
    Agent.update(gh, &%{&1 | hooks: [stale | &1.hooks]})
    writes_before = writes(gh)

    assert {:ok, r} = GitHubProvisioner.setup(project)
    assert {:kept, ^stored} = r.webhook
    assert r.duplicate_hooks == [50]
    assert writes(gh) == writes_before

    assert {:ok, r2} = GitHubProvisioner.setup(project, prune_previous: true)
    assert {:kept, ^stored} = r2.webhook
    assert r2.removed_hooks == [50]
    assert Enum.map(state(gh).hooks, & &1["id"]) == [stored]
  end

  test "a hook for our URL that is not the stored one is updated, not trusted", %{
    gh: gh,
    project: project
  } do
    connect!()
    {:ok, _} = GitHubProvisioner.setup(project)
    # the stored hook is gone; an unknown one for our URL remains
    other = %{
      "id" => 60,
      "events" => ["push"],
      "active" => true,
      "config" => %{"url" => webhook_url()}
    }

    Agent.update(gh, &%{&1 | hooks: [other]})

    assert {:ok, r} = GitHubProvisioner.setup(project)
    assert {:updated, 60} = r.webhook
    assert [%{"id" => 60} = hook] = state(gh).hooks
    assert hook["config"]["secret"] == secret(project.slug, "github_webhook_secret")
    assert secret(project.slug, "github_webhook_id") == "60"
  end

  test "deprovision addresses owner/repo and removes every OpsCenter key", %{
    gh: gh,
    project: project
  } do
    connect!()
    {:ok, _} = GitHubProvisioner.setup(project)
    {:ok, _} = GitHubProvisioner.setup(project, rotate_key: true)
    Agent.update(gh, &%{&1 | keys: &1.keys ++ [%{"id" => 1, "title" => "manual build key"}]})
    assert length(state(gh).keys) == 3

    GitHubProvisioner.deprovision(project)

    assert Enum.map(state(gh).keys, & &1["id"]) == [1]
    assert state(gh).hooks == []

    for {m, path, _} <- state(gh).requests,
        m == "DELETE",
        do: assert(String.starts_with?(path, "/repos/acme/web-app/"))
  end

  describe "project_for_repo/1 (webhook lookup)" do
    test "matches a git@ or https repo by owner/repo, case-insensitively", %{project: project} do
      assert GitHubProvisioner.project_for_repo("acme/web-app").id == project.id
      assert GitHubProvisioner.project_for_repo("Acme/Web-App").id == project.id
    end

    test "falls back to slug == repo name, and nil when nothing matches", %{project: project} do
      assert GitHubProvisioner.project_for_repo("other/#{project.slug}").id == project.id
      assert GitHubProvisioner.project_for_repo("acme/nothing") == nil
    end
  end

  test "an inactive (staged) build-agent binding to the project's key is activated (B-34)", %{
    project: project
  } do
    connect!()
    env = "DEPLOY_KEY_" <> String.upcase(project.slug)

    {:ok, _} =
      ContainerBinding.create_binding(
        %{
          project_slug: "build_agent",
          env_var_name: env,
          secret_service: project.slug,
          secret_key: "deploy_ssh_key",
          via: :bundle,
          is_active: false
        },
        authorize?: false
      )

    assert {:ok, result} = GitHubProvisioner.setup(project)
    assert result.binding == :activated

    assert [%{is_active: true}] =
             ContainerBinding
             |> Ash.Query.filter(project_slug == "build_agent" and env_var_name == ^env)
             |> Ash.read!(authorize?: false)

    assert {:ok, again} = GitHubProvisioner.setup(project)
    assert again.binding == :ok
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

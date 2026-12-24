defmodule OpsCenter.Infrastructure.GitHubProvisioner do
  @moduledoc """
  Orchestrates GitHub-side setup for a project:
  1. Generates an Ed25519 SSH keypair
  2. Adds the public key as a deploy key on the GitHub repo
  3. Creates a push webhook pointing at OpsCenter's webhook endpoint
  4. Stores the private key and webhook secret via the Secret/ContainerBinding system
  """

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubApp
  alias OpsCenter.Infrastructure.GitHubClient
  alias OpsCenter.Infrastructure.GitHubToken

  require Ash.Query
  require Logger

  # ── coding-agent service write-access (B-468) ──────────────────────────────────
  #
  # The optional coding-agent service pushes `agent/<job>` branches to its
  # target repos, so it needs WRITE deploy keys — distinct from the build
  # agent's read-only `github-<slug>` keys. Key material is stored as secrets
  # under the coding-agent secret service and delivered to the coding-agent
  # project's VM as `AGENT_DEPLOY_KEY_<SLUG>` env vars.
  #
  # Both names are installation config (`:coding_agent_project_slug`,
  # `:coding_agent_secret_service`); they default to "coding_agent".
  defp agent_service, do: Application.get_env(:ops_center, :coding_agent_secret_service, agent_project_slug())

  # GitHub deploy-key title prefix; existing keys are matched by title, so an
  # installation that provisioned under another prefix keeps it via config.
  defp agent_key_title, do: Application.get_env(:ops_center, :coding_agent_key_title_prefix, "Coding-agent")

  @doc "Project slug of the optional coding-agent service (config `:coding_agent_project_slug`)."
  def agent_project_slug, do: Application.get_env(:ops_center, :coding_agent_project_slug, "coding_agent")

  # Slug (checkout key the agent uses) => "owner/repo" on GitHub.
  # B-4729 scrub: supplied by the installation, not baked in — which repos
  # the coding agent may push to is a per-org decision (your ops-center-mgmt
  # fork carries your map). Example:
  #
  #     config :ops_center, :agent_target_repos, %{
  #       "my_app" => "my-org/my_app"
  #     }
  #
  # (The forge must map slugs the same way — its :git repo_names config.)
  defp agent_target_repos_all do
    Application.get_env(:ops_center, :agent_target_repos, %{})
  end

  # (the branch-overrides table here was emptied and is now retired entirely —
  # with nothing to look up, callers pass the default branch straight through)

  # (B-2167) The private-dependency-repo read-key machinery
  # (`@agent_dep_repos` + `provision_agent_dep_access/1`) is gone: its only
  # entry was a retired harvester, which is retired (the harvest pipeline moved into
  # recollect, B-2163..B-2165; example_app no longer depends on it). If a future
  # private dep appears, reintroduce read-only keys per repo then.

  @doc """
  Provision GitHub integration for a project (first provisioning). Goes
  through `setup/2`, so it is safe on a project that already has a key or a
  hook. Returns `{:ok, %{deploy_key_id: id, webhook_id: id}}` or `{:error, reason}`.
  """
  def provision(project) do
    case setup(project) do
      {:ok, result} ->
        {:ok, %{deploy_key_id: elem(result.deploy_key, 1), webhook_id: hook_id(result.webhook)}}

      {:error, _} = err ->
        err
    end
  end

  defp hook_id({_, id}), do: id
  defp hook_id(_), do: nil

  @doc """
  B-24: set up, or check, a project's GitHub integration through the connected
  account. Safe to run again.

  * Deploy key `OpsCenter deploy (<slug>)`, read-only: kept when the stored
    `deploy_ssh_key` and a key with that title both exist. Otherwise same-title
    orphans are removed and a new key is added and stored.
    `rotate_key: true` adds a new key and keeps the previous managed ones (the
    build agent reloads with the new one first); `prune_previous: true` then
    removes managed keys other than the stored id. Keys with other titles are
    reported in `:other_keys` and never removed.
  * Push webhook to OpsCenter (`webhook: true`, the default): kept when a hook
    with OpsCenter's URL exists and a secret is stored. A hook without a stored
    secret (or on `rotate_key`) gets a new secret on GitHub first, then in the
    vault. Otherwise one is created.
  * The build agent's `DEPLOY_KEY_<SLUG>` binding is created when absent.

  Returns `{:ok, %{deploy_key: {:kept | :created, id}, webhook: {:kept |
  :updated | :created, id} | :skipped, previous_keys: [id], removed_keys: [id],
  other_keys: [%{id, title, read_only}], binding: :ok | :activated | {:elsewhere, service,
  key}}}`, `{:error, :github_not_connected}`, `{:error, {:not_github, repo}}`
  or `{:error, {step, reason}}`.
  """
  def setup(project, opts \\ []) do
    rotate? = Keyword.get(opts, :rotate_key, false)
    prune? = Keyword.get(opts, :prune_previous, false)
    # B-5295: the GitHub App's webhook delivers pushes for every repo it is
    # installed on, so a per-repo hook is only made when asked for.
    app_hook? = GitHubApp.delivers_pushes?()
    webhook? = Keyword.get(opts, :webhook, not app_hook?)
    # Test seam: the vault write (Secret.set_secret/5).
    store = Keyword.get(opts, :store_fun, &Secret.set_secret/5)

    with {:combo, false} <- {:combo, rotate? and prune?},
         {:token, {:ok, token}} <- {:token, load_github_token()},
         {:repo, {:ok, owner_repo}} <- {:repo, GitHubClient.owner_repo(project.repo)},
         {:ok, key_result} <-
           ensure_project_key(token, project, owner_repo, rotate?, prune?, store),
         {:ok, hooks} <-
           maybe_ensure_webhook(webhook?, token, project, owner_repo, rotate?, prune?, store) do
      binding = ensure_build_agent_binding(project.slug)

      hooks =
        if app_hook? and not Keyword.has_key?(opts, :webhook),
          do: %{hooks | webhook: :app},
          else: hooks

      webhook = hooks.webhook

      Logger.info(
        "GitHub setup for #{project.slug}: key=#{inspect(key_result.deploy_key)} webhook=#{inspect(webhook)} removed=#{inspect(key_result.removed_keys)}"
      )

      {:ok, key_result |> Map.merge(hooks) |> Map.put(:binding, binding)}
    else
      {:combo, true} -> {:error, :rotate_and_prune}
      {:token, _} -> {:error, :github_not_connected}
      {:repo, :error} -> {:error, {:not_github, project.repo}}
      {:error, {_step, {401, _}}} -> token_rejected()
      {:error, _} = err -> err
    end
  end

  defp project_key_title(slug), do: "OpsCenter deploy (#{slug})"

  @doc """
  B-24: the project a GitHub delivery is for, from its `repository.full_name`.
  Matches the project's repo as owner/repo in any URL form (case-insensitive:
  GitHub's casing can differ from the URL's), then the raw repo string, then
  slug == repo name. `nil` when nothing matches.
  """
  def project_for_repo(full_name) when is_binary(full_name) do
    wanted = String.downcase(full_name)
    # authz: webhook lookup, the request is authenticated by HMAC afterwards
    projects = Ash.read!(Project, authorize?: false)

    Enum.find(projects, fn p ->
      case GitHubClient.owner_repo(p.repo) do
        {:ok, o} -> String.downcase(o) == wanted
        :error -> p.repo == full_name
      end
    end) ||
      Enum.find(projects, &(&1.slug == full_name |> String.split("/") |> List.last()))
  end

  def project_for_repo(_), do: nil

  defp ensure_project_key(token, project, owner_repo, rotate?, prune?, store) do
    title = project_key_title(project.slug)

    with {:ok, keys} <- list_keys(token, owner_repo) do
      managed = for %{"title" => ^title, "id" => id} <- keys, do: id

      other =
        for %{"title" => t, "id" => id} = k <- keys,
            t != title,
            do: %{id: id, title: t, read_only: Map.get(k, "read_only")}

      stored_id = stored_key_id(project.slug)
      stored? = secret_present?(project.slug, "deploy_ssh_key") and stored_id in managed

      if stored? and not rotate? do
        previous = managed -- [stored_id]
        removed = if prune?, do: delete_keys(token, owner_repo, previous), else: []

        {:ok,
         %{
           deploy_key: {:kept, stored_id},
           previous_keys: previous -- removed,
           removed_keys: removed,
           other_keys: other
         }}
      else
        # No usable stored key: same-title keys are orphans. On a rotation
        # the managed keys stay until prune_previous, so the build agent can
        # reload with the new one first.
        orphans_removed = if stored?, do: [], else: delete_keys(token, owner_repo, managed)
        kept_previous = if stored?, do: managed, else: []

        with {:ok, new_id} <- add_project_key(token, project, owner_repo, title, store) do
          {:ok,
           %{
             deploy_key: {:created, new_id},
             previous_keys: kept_previous,
             removed_keys: orphans_removed,
             other_keys: other
           }}
        end
      end
    end
  end

  defp list_keys(token, owner_repo) do
    case GitHubClient.list_deploy_keys(token, owner_repo) do
      {:ok, keys} when is_list(keys) -> {:ok, keys}
      {:ok, other} -> {:error, {:list_deploy_keys, {:unexpected, other}}}
      {:error, reason} -> {:error, {:list_deploy_keys, reason}}
    end
  end

  defp delete_keys(token, owner_repo, ids) do
    for id <- ids, GitHubClient.delete_deploy_key(token, owner_repo, id) == :ok, do: id
  end

  defp add_project_key(token, project, owner_repo, title, store) do
    {:ok, {private_key_pem, public_key_openssh}} = generate_ssh_keypair()

    case GitHubClient.add_deploy_key(token, owner_repo, title, public_key_openssh, true) do
      {:ok, %{"id" => id}} when is_integer(id) ->
        # The pem first: a failure after it leaves pem-without-id, which the
        # next run treats as unstored (the GitHub key becomes an orphan).
        with :ok <-
               store_project_secrets(
                 project.slug,
                 [deploy_ssh_key: private_key_pem, github_deploy_key_id: to_string(id)],
                 store
               ) do
          {:ok, id}
        end

      {:ok, other} ->
        {:error, {:add_deploy_key, {:unexpected, other}}}

      {:error, reason} ->
        {:error, {:add_deploy_key, reason}}
    end
  end

  defp maybe_ensure_webhook(false, _token, _project, _owner_repo, _rotate?, _prune?, _store),
    do: {:ok, %{webhook: :skipped, duplicate_hooks: [], removed_hooks: []}}

  defp maybe_ensure_webhook(true, token, project, owner_repo, rotate?, prune?, store) do
    url = webhook_url()

    with {:ok, hooks} <- list_hooks(token, owner_repo) do
      stored_id = stored_hook_id(project.slug)

      # The hook holding the stored secret first: GitHub's list order says
      # nothing about which one verifies.
      for_result = for(%{"config" => %{"url" => ^url}} = h <- hooks, do: h)
      ours = Enum.sort_by(for_result, &(&1["id"] != stored_id))

      stored? = secret_present?(project.slug, "github_webhook_secret")

      result =
        case ours do
          [hook | _] ->
            if stored? and not rotate? and hook["id"] == stored_id and healthy_hook?(hook),
              do: {:ok, {:kept, hook["id"]}},
              else: update_hook(token, project, owner_repo, hook["id"], url, store)

          [] ->
            create_hook(token, project, owner_repo, url, store)
        end

      with {:ok, webhook} <- result do
        # Every extra hook for our URL holds an old secret and fails each delivery.
        dups = ours |> Enum.drop(1) |> Enum.map(& &1["id"])

        removed =
          if prune?,
            do: for(id <- dups, GitHubClient.delete_webhook(token, owner_repo, id) == :ok, do: id),
            else: []

        {:ok, %{webhook: webhook, duplicate_hooks: dups -- removed, removed_hooks: removed}}
      end
    end
  end

  defp healthy_hook?(hook),
    do: Map.get(hook, "active", true) != false and "push" in List.wrap(Map.get(hook, "events", ["push"]))

  defp update_hook(token, project, owner_repo, id, url, store) do
    webhook_secret = generate_webhook_secret()

    case GitHubClient.update_webhook(token, owner_repo, id, url, webhook_secret) do
      {:ok, _} ->
        with :ok <- store_hook_secrets(project.slug, webhook_secret, id, store),
             do: {:ok, {:updated, id}}

      {:error, reason} ->
        {:error, {:update_webhook, reason}}
    end
  end

  defp create_hook(token, project, owner_repo, url, store) do
    webhook_secret = generate_webhook_secret()

    case GitHubClient.create_webhook(token, owner_repo, url, webhook_secret) do
      {:ok, %{"id" => id}} when is_integer(id) ->
        with :ok <- store_hook_secrets(project.slug, webhook_secret, id, store),
             do: {:ok, {:created, id}}

      {:ok, other} ->
        {:error, {:create_webhook, {:unexpected, other}}}

      {:error, reason} ->
        {:error, {:create_webhook, reason}}
    end
  end

  defp store_hook_secrets(slug, webhook_secret, id, store) do
    store_project_secrets(
      slug,
      [github_webhook_secret: webhook_secret, github_webhook_id: to_string(id)],
      store
    )
  end

  defp list_hooks(token, owner_repo) do
    case GitHubClient.list_webhooks(token, owner_repo) do
      {:ok, hooks} when is_list(hooks) -> {:ok, hooks}
      {:ok, other} -> {:error, {:list_webhooks, {:unexpected, other}}}
      {:error, reason} -> {:error, {:list_webhooks, reason}}
    end
  end

  defp webhook_url do
    host =
      Application.get_env(:ops_center, OpsCenterWeb.Endpoint)[:url][:host] ||
        OpsCenter.Site.public_host()

    "https://#{host}/api/webhooks/github"
  end

  defp stored_key_id(slug) do
    with {:ok, id} <- load_secret(slug, "github_deploy_key_id"),
         {int, ""} <- Integer.parse(id) do
      int
    else
      _ -> nil
    end
  end

  defp stored_hook_id(slug) do
    with {:ok, id} <- load_secret(slug, "github_webhook_id"),
         {int, ""} <- Integer.parse(id) do
      int
    else
      _ -> nil
    end
  end

  defp secret_present?(service, key), do: match?({:ok, _}, load_secret(service, key))

  # The binding is created when absent; one that points at another secret is
  # reported, not changed (an operator wired it on purpose).
  defp ensure_build_agent_binding(slug) do
    case build_agent_binding(build_agent_deploy_key_env(slug)) do
      nil ->
        case bind_deploy_key_for_build_agent(slug) do
          :ok -> :ok
          {:error, reason} -> {:error, reason}
        end

      %{secret_service: ^slug, secret_key: "deploy_ssh_key", is_active: false} = binding ->
        # B-34: a staged binding waits for its value; setup just stored it.
        case Ash.update(binding, %{is_active: true}, action: :update, authorize?: false) do
          {:ok, _} -> :activated
          {:error, reason} -> {:error, reason}
        end

      %{secret_service: ^slug, secret_key: "deploy_ssh_key"} ->
        :ok

      %{secret_service: service, secret_key: key} ->
        {:elsewhere, service, key}
    end
  end

  @doc """
  Remove GitHub integration for a project.
  Deletes the deploy key and webhook from GitHub, then removes stored secrets.
  """
  def deprovision(project) do
    token_result = load_github_token()

    # Best-effort cleanup — don't fail if token is missing
    if match?({:ok, _}, token_result) do
      {:ok, token} = token_result

      with {:ok, owner_repo} <- GitHubClient.owner_repo(project.repo) do
        # B-24: every OpsCenter key for the project (a rotation without prune
        # leaves more than the stored one); keys added by hand stay.
        title = project_key_title(project.slug)

        case GitHubClient.list_deploy_keys(token, owner_repo) do
          {:ok, keys} when is_list(keys) ->
            for %{"title" => ^title, "id" => id} <- keys,
                do: GitHubClient.delete_deploy_key(token, owner_repo, id)

          _ ->
            with {:ok, key_id} <- load_secret(project.slug, "github_deploy_key_id"),
                 do: GitHubClient.delete_deploy_key(token, owner_repo, key_id)
        end

        with {:ok, hook_id} <- load_secret(project.slug, "github_webhook_id"),
             do: GitHubClient.delete_webhook(token, owner_repo, hook_id)
      end
    end

    # Remove stored secrets
    for key <- ~w(deploy_ssh_key github_webhook_secret github_deploy_key_id github_webhook_id) do
      case Secret.get_by_service_and_key(project.slug, key,
             authorize?: false,
             not_found_error?: false
           ) do
        {:ok, secret} when not is_nil(secret) ->
          Ash.destroy(secret, authorize?: false)

        _ ->
          :ok
      end
    end

    # Stop delivering the key to the build VM (B-1206).
    unbind_deploy_key_for_build_agent(project.slug)

    :ok
  end

  @doc """
  Check if a project has GitHub integration configured.
  """
  def configured?(project_slug) do
    case Secret.get_by_service_and_key(project_slug, "github_deploy_key_id",
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{is_active: true}} -> true
      _ -> false
    end
  end

  @doc """
  Whether a GitHub credential is stored (a GitHub App installation or an OAuth
  token). Whether GitHub still accepts it is `GitHubToken.status/0` (B-5293).
  """
  def github_connected?, do: GitHubToken.mode() != :none

  @doc "Get the connected GitHub username, if any."
  def github_username do
    case load_secret("github", "username") do
      {:ok, username} -> username
      _ -> nil
    end
  end

  # ── Private ──────────────────────────────────────────────────────────

  # B-5293: the installation token, or the stored OAuth token
  defp load_github_token, do: GitHubToken.get()

  defp token_rejected do
    GitHubToken.rejected(:provisioner, 401)
    {:error, :github_token_rejected}
  end

  defp load_secret(service, key) do
    case Secret.get_by_service_and_key(service, key,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{encrypted_value: encrypted, is_active: true}} when not is_nil(encrypted) ->
        OpsCenter.Vault.decrypt(encrypted)

      _ ->
        {:error, :not_found}
    end
  end

  defp generate_ssh_keypair do
    # Generate Ed25519 keypair using Erlang's :public_key
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

    # Format private key as OpenSSH PEM
    private_key_pem = encode_openssh_private_key(pub, priv)

    # Format public key as OpenSSH format: "ssh-ed25519 <base64-blob>"
    public_key_openssh = encode_openssh_public_key(pub)

    {:ok, {private_key_pem, public_key_openssh}}
  end

  defp encode_openssh_public_key(pub) do
    key_type = "ssh-ed25519"

    blob =
      <<byte_size(key_type)::32>> <>
        key_type <>
        <<byte_size(pub)::32>> <>
        pub

    "ssh-ed25519 #{Base.encode64(blob)} ops-center-deploy"
  end

  defp encode_openssh_private_key(pub, priv) do
    # Build an OpenSSH-format private key that ssh/git can use
    # This follows the openssh-portable PROTOCOL.key format
    key_type = "ssh-ed25519"
    check_int = :crypto.strong_rand_bytes(4)
    comment = "ops-center-deploy"

    # Public key section
    pub_blob =
      <<byte_size(key_type)::32>> <>
        key_type <>
        <<byte_size(pub)::32>> <>
        pub

    # Private key section (check_int repeated, then key data, then comment, then padding)
    priv_blob =
      check_int <>
        check_int <>
        <<byte_size(key_type)::32>> <>
        key_type <>
        <<byte_size(pub)::32>> <>
        pub <>
        <<byte_size(priv <> pub)::32>> <>
        (priv <> pub) <>
        <<byte_size(comment)::32>> <>
        comment

    # Pad to block size (8 bytes for none cipher)
    pad_len = rem(8 - rem(byte_size(priv_blob), 8), 8)
    padding = 1..max(pad_len, 1) |> Enum.to_list() |> Enum.take(pad_len) |> :binary.list_to_bin()
    priv_blob = priv_blob <> padding

    cipher = "none"
    kdf = "none"
    kdf_options = ""
    num_keys = 1

    body =
      "openssh-key-v1\0" <>
        <<byte_size(cipher)::32>> <>
        cipher <>
        <<byte_size(kdf)::32>> <>
        kdf <>
        <<byte_size(kdf_options)::32>> <>
        kdf_options <>
        <<num_keys::32>> <>
        <<byte_size(pub_blob)::32>> <>
        pub_blob <>
        <<byte_size(priv_blob)::32>> <>
        priv_blob

    encoded = Base.encode64(body, padding: true)
    lines = for <<chunk::binary-70 <- encoded>>, do: chunk

    remainder =
      binary_part(encoded, div(byte_size(encoded), 70) * 70, rem(byte_size(encoded), 70))

    lines = if remainder == "", do: lines, else: lines ++ [remainder]

    "-----BEGIN OPENSSH PRIVATE KEY-----\n" <>
      Enum.join(lines, "\n") <>
      "\n-----END OPENSSH PRIVATE KEY-----\n"
  end

  defp generate_webhook_secret do
    32 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  end

  # :ok, or {:error, {:store_secrets, reason}} at the first failed write
  # (later ones are not attempted).
  defp store_project_secrets(project_slug, secrets, store) do
    Enum.reduce_while(secrets, :ok, fn {key, value}, :ok ->
      case store.(project_slug, to_string(key), value, "GitHub integration: #{key}", authorize?: false) do
        :ok -> {:cont, :ok}
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:store_secrets, reason}}}
        other -> {:halt, {:error, {:store_secrets, other}}}
      end
    end)
  end

  # B-1206: how the build VM gets a project's read-only deploy key.
  #
  # This used to `ssh root@<build_vm_ip>` from `default_host()`. Both are static
  # config that still pointed at an old host (172.20.1.11 from 172.20.1.1,
  # decommissioned 2026-06-17), and the ops_center VM has no ssh client anyway,
  # so every install and removal since June failed while logging only a warning.
  # coding_agent (provisioned 2026-07-07) only works because someone added its
  # binding by hand.
  #
  # The build VM already receives keys another way: a `:bundle` ContainerBinding
  # `DEPLOY_KEY_<SLUG>` on build_agent, which ops_center_runtime applies to its env at
  # boot and build_pipeline's `materialize_deploy_keys/0` writes to
  # /root/.ssh/deploy_key_<slug> (plus the github-<slug> SSH alias). So
  # provisioning declares that binding, pointing at the `<slug>/deploy_ssh_key`
  # secret it just stored. The binding moves build_agent's desired_config_hash,
  # and the reconciler delivers it. No host address involved, so a build_agent
  # move cannot break it.
  @build_agent_slug "build_agent"

  @doc false
  # Public for tests.
  def build_agent_deploy_key_env(project_slug), do: "DEPLOY_KEY_" <> String.upcase(project_slug)

  @doc false
  def bind_deploy_key_for_build_agent(project_slug) do
    env = build_agent_deploy_key_env(project_slug)

    case build_agent_binding(env) do
      nil ->
        %{
          project_slug: @build_agent_slug,
          env_var_name: env,
          secret_service: project_slug,
          secret_key: "deploy_ssh_key",
          via: :bundle,
          description: "Read-only GitHub deploy key for #{project_slug}, materialized by build_agent (B-1206)"
        }
        |> ContainerBinding.create_binding(authorize?: false)
        |> case do
          {:ok, _} ->
            :ok

          {:error, err} ->
            Logger.error("Could not bind #{env} on build_agent: #{inspect(err)}")
            {:error, err}
        end

      _existing ->
        :ok
    end
  end

  @doc false
  def unbind_deploy_key_for_build_agent(project_slug) do
    env = build_agent_deploy_key_env(project_slug)

    case build_agent_binding(env) do
      nil ->
        :ok

      binding ->
        case ContainerBinding.delete_binding(binding, authorize?: false) do
          :ok ->
            :ok

          {:error, err} ->
            Logger.error("Could not remove #{env} from build_agent: #{inspect(err)}")
            {:error, err}
        end
    end
  end

  # Active or not: an inactive leftover still holds the unique
  # (project_slug, env_var_name) slot, so treat it as present.
  defp build_agent_binding(env) do
    ContainerBinding
    |> Ash.Query.filter(project_slug == ^@build_agent_slug and env_var_name == ^env)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, binding} -> binding
      _ -> nil
    end
  end

  # ── coding-agent service write-access provisioning (B-468) ─────────────────────

  @doc """
  Default target-repo map for coding-agent service write access (`slug => "owner/repo"`).
  """
  def agent_target_repos, do: agent_target_repos_all()

  @doc """
  Provision write-enabled deploy keys + `main` branch protection for the
  coding-agent service coder across its target repos (B-468).

  For each `slug => "owner/repo"` (defaults to `agent_target_repos/0`):

    1. Reuse the existing write key when a stored secret + same-title GitHub key
       are already present (idempotent); otherwise generate a fresh Ed25519
       keypair and add it as a **write** deploy key (`read_only: false`).
    2. Store the private key as `<secret service>/deploy_key_<slug>`.
    3. Create the `:env_file` binding `AGENT_DEPLOY_KEY_<SLUG>` on the coding-agent service
       project (skipped, with a note, if the project row doesn't exist yet —
       B-022 creates it; call `ensure_agent_bindings/1` afterwards).
    4. Protect `main` (unless `branch_protection: false`) so the non-admin
       deploy key cannot push `main`, while a repo admin still can
       (`enforce_admins: false`) — the fleet's push-to-main deploy trigger is
       preserved and only the agent is fenced.

  The build agent's read-only `github-<slug>` keys are never touched — this is a
  distinct key + alias namespace.

  Options:
    * `:repos` — override the target map.
    * `:agent_project_slug` — default `agent_project_slug/0`.
    * `:branch` — default `"main"`.
    * `:branch_protection` — default `true`.
    * `:protection_opts` — forwarded to `GitHubClient.set_branch_protection/4`.

  Returns `{:ok, %{slug => result_map}}` | `{:error, :github_token_missing}`.
  Per-repo `result_map` records `:deploy_key`, `:secret`, `:binding`,
  `:branch_protection` outcomes so a partial run is legible. Re-running is
  idempotent: when a stored secret + same-title key already exist the key is
  reported `{:exists, ids}` and the secret is kept; orphan same-title keys (no
  usable secret) are pruned before a fresh one is minted, so duplicates can't
  accumulate.
  """
  def provision_agent_write_access(opts \\ []) do
    target_repos = Keyword.get(opts, :repos, agent_target_repos_all())
    agent_slug = Keyword.get(opts, :agent_project_slug, agent_project_slug())
    branch = Keyword.get(opts, :branch, "main")
    protect? = Keyword.get(opts, :branch_protection, true)
    protection_opts = Keyword.get(opts, :protection_opts, [])

    case load_github_token() do
      {:ok, token} ->
        project = agent_project(agent_slug)

        results =
          Map.new(target_repos, fn {slug, owner_repo} ->
            {slug,
             provision_agent_repo(
               token,
               agent_slug,
               project,
               slug,
               owner_repo,
               # (@agent_repo_branches is an emptied overrides map — Elixir 1.20's
               # type system proves Map.get on it always returns the default, so
               # the override lookup was retired with the table)
               branch,
               protect?,
               protection_opts
             )}
          end)

        {:ok, results}

      _ ->
        {:error, :github_token_missing}
    end
  end

  @doc """
  (Re)create the `:env_file` `AGENT_DEPLOY_KEY_<SLUG>` bindings on the coding-agent service
  project from already-stored `<secret service>/deploy_key_<slug>` secrets.

  For B-022: once the coding-agent service project row exists, call this to wire the
  bindings that `provision_agent_write_access/1` had to skip. Idempotent.
  """
  def ensure_agent_bindings(agent_slug \\ agent_project_slug(), slugs \\ nil) do
    slugs = slugs || Map.keys(agent_target_repos_all())

    case agent_project(agent_slug) do
      nil ->
        {:error, {:no_project, agent_slug}}

      _project ->
        {:ok, Map.new(slugs, fn slug -> {slug, ensure_agent_binding(agent_slug, slug)} end)}
    end
  end

  defp provision_agent_repo(
         token,
         agent_slug,
         project,
         slug,
         owner_repo,
         branch,
         protect?,
         protection_opts,
         read_only \\ false
       ) do
    {key_result, secret_result} = ensure_write_key(token, agent_slug, slug, owner_repo, read_only)

    %{
      owner_repo: owner_repo,
      deploy_key: key_result,
      secret: secret_result,
      binding: maybe_bind_agent_key(project, agent_slug, slug),
      branch_protection:
        if(protect?,
          do: protect_branch(token, owner_repo, branch, protection_opts),
          else: :skipped
        )
    }
  end

  # Idempotent write-key provisioning. GitHub dedups deploy keys by key MATERIAL,
  # not title, so a naive "generate + add" every run piles up duplicate keys (and
  # overwrites the stored secret with a fresh, mismatched pair). Instead:
  #
  #   * If a stored secret AND a same-title key already exist → keep both (skip).
  #   * Otherwise → delete any orphan same-title keys (title present but no usable
  #     secret, e.g. a half-run), then generate + add + store one fresh keypair.
  #
  # Returns `{key_result, secret_result}`.
  defp ensure_write_key(token, agent_slug, slug, owner_repo, read_only) do
    title =
      if read_only,
        do: "#{agent_key_title()} read (#{slug})",
        else: "#{agent_key_title()} write (#{slug})"

    existing_ids = agent_key_ids(token, owner_repo, title)

    if agent_deploy_key_present?(slug) and existing_ids != [] do
      {{:exists, existing_ids}, :kept}
    else
      # Drop any orphan same-title keys before minting a new one, so re-provision
      # can't accumulate duplicates.
      for id <- existing_ids, do: GitHubClient.delete_deploy_key(token, owner_repo, id)

      {:ok, {private_key_pem, public_key_openssh}} = generate_ssh_keypair()

      case GitHubClient.add_deploy_key(token, owner_repo, title, public_key_openssh, read_only) do
        {:ok, resp} ->
          {{:ok, resp["id"]}, store_agent_deploy_key(agent_slug, slug, owner_repo, private_key_pem)}

        error ->
          {error, :skipped}
      end
    end
  end

  defp agent_key_ids(token, owner_repo, title) do
    case GitHubClient.list_deploy_keys(token, owner_repo) do
      {:ok, keys} when is_list(keys) ->
        for %{"title" => ^title, "id" => id} <- keys, do: id

      _ ->
        []
    end
  end

  defp agent_deploy_key_present?(slug) do
    case Secret.get_by_service_and_key(agent_service(), "deploy_key_#{slug}",
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{encrypted_value: e}} when not is_nil(e) -> true
      _ -> false
    end
  end

  defp store_agent_deploy_key(agent_slug, slug, owner_repo, private_key_pem) do
    Secret.set_secret(
      agent_service(),
      "deploy_key_#{slug}",
      private_key_pem,
      "Coding-agent write deploy key for #{owner_repo} (B-468), delivered as AGENT_DEPLOY_KEY_#{String.upcase(slug)} to #{agent_slug}",
      authorize?: false
    )
  end

  defp protect_branch(token, owner_repo, branch, protection_opts) do
    case GitHubClient.set_branch_protection(token, owner_repo, branch, protection_opts) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  # Bind only when the coding-agent service project already exists; otherwise B-022 +
  # ensure_agent_bindings/1 wire it later. Never fails the run.
  defp maybe_bind_agent_key(nil, _agent_slug, _slug), do: :deferred_no_project

  defp maybe_bind_agent_key(_project, agent_slug, slug), do: ensure_agent_binding(agent_slug, slug)

  defp ensure_agent_binding(agent_slug, slug) do
    attrs = %{
      project_slug: agent_slug,
      env_var_name: "AGENT_DEPLOY_KEY_#{String.upcase(slug)}",
      secret_service: agent_service(),
      secret_key: "deploy_key_#{slug}",
      # :env_file, NOT :bundle — the coding-agent service has no ops_center_runtime, so the sealed
      # bundle is never fetched/applied; GitAuth reads AGENT_DEPLOY_KEY_<SLUG>
      # from System.get_env, which is populated from /etc/firecracker/<slug>.env.
      via: :env_file,
      description: "Coding-agent write deploy key for #{slug} (B-468)"
    }

    case ContainerBinding.create_binding(attrs, authorize?: false) do
      {:ok, _} -> :ok
      {:error, err} -> {:error, err}
    end
  end

  defp agent_project(agent_slug) do
    case Project.by_slug(agent_slug, authorize?: false, not_found_error?: false) do
      {:ok, project} -> project
      _ -> nil
    end
  end
end

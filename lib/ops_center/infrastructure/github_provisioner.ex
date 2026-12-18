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
  alias OpsCenter.Infrastructure.GitHubClient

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
  Provision GitHub integration for a project.
  Requires a GitHub OAuth token to be stored as Secret ("github", "access_token").
  Returns {:ok, %{deploy_key_id: id, webhook_id: id}} or {:error, reason}.
  """
  def provision(project) do
    with {:ok, token} <- load_github_token(),
         {:ok, {private_key_pem, public_key_openssh}} <- generate_ssh_keypair(),
         {:ok, deploy_key_resp} <-
           add_deploy_key(token, project, public_key_openssh),
         webhook_secret = generate_webhook_secret(),
         {:ok, webhook_resp} <-
           create_webhook(token, project, webhook_secret) do
      deploy_key_id = deploy_key_resp["id"]
      webhook_id = webhook_resp["id"]

      # Store everything in the secret engine
      store_project_secrets(project.slug, %{
        deploy_ssh_key: private_key_pem,
        github_webhook_secret: webhook_secret,
        github_deploy_key_id: to_string(deploy_key_id),
        github_webhook_id: to_string(webhook_id)
      })

      # Deliver the key to the build VM for git clone access (B-1206).
      bind_deploy_key_for_build_agent(project.slug)

      Logger.info("GitHub provisioned for #{project.slug}: deploy_key=#{deploy_key_id}, webhook=#{webhook_id}")

      {:ok, %{deploy_key_id: deploy_key_id, webhook_id: webhook_id}}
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

      # Delete deploy key
      case load_secret(project.slug, "github_deploy_key_id") do
        {:ok, key_id} ->
          GitHubClient.delete_deploy_key(token, project.repo, key_id)

        _ ->
          :ok
      end

      # Delete webhook
      case load_secret(project.slug, "github_webhook_id") do
        {:ok, hook_id} ->
          GitHubClient.delete_webhook(token, project.repo, hook_id)

        _ ->
          :ok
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
  Check if a GitHub OAuth token is stored and valid.
  """
  def github_connected? do
    case load_github_token() do
      {:ok, _} -> true
      _ -> false
    end
  end

  @doc "Get the connected GitHub username, if any."
  def github_username do
    case load_secret("github", "username") do
      {:ok, username} -> username
      _ -> nil
    end
  end

  # ── Private ──────────────────────────────────────────────────────────

  defp load_github_token do
    load_secret("github", "access_token")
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

  defp add_deploy_key(token, project, public_key_openssh) do
    title = "OpsCenter deploy (#{project.slug})"

    case GitHubClient.add_deploy_key(token, project.repo, title, public_key_openssh) do
      {:ok, resp} ->
        {:ok, resp}

      {:error, {:already_exists, _msg}} ->
        # Key already exists — this is fine for re-provisioning
        Logger.info("Deploy key already exists for #{project.repo}, skipping")
        {:ok, %{"id" => 0}}

      error ->
        error
    end
  end

  defp create_webhook(token, project, webhook_secret) do
    # Build webhook URL from PHX_HOST
    host =
      Application.get_env(:ops_center, OpsCenterWeb.Endpoint)[:url][:host] ||
        OpsCenter.Site.public_host()

    webhook_url = "https://#{host}/api/webhooks/github"

    case GitHubClient.create_webhook(token, project.repo, webhook_url, webhook_secret) do
      {:ok, resp} ->
        {:ok, resp}

      {:error, {:already_exists, _msg}} ->
        Logger.info("Webhook already exists for #{project.repo}, skipping")
        {:ok, %{"id" => 0}}

      error ->
        error
    end
  end

  defp generate_webhook_secret do
    32 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  end

  defp store_project_secrets(project_slug, secrets) do
    for {key, value} <- secrets do
      Secret.set_secret(
        project_slug,
        to_string(key),
        value,
        "GitHub integration: #{key}",
        authorize?: false
      )
    end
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

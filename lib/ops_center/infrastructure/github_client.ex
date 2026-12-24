defmodule OpsCenter.Infrastructure.GitHubClient do
  @moduledoc """
  GitHub REST API client for managing deploy keys and webhooks.
  Uses the stored OAuth token to authenticate.
  """

  @api_base "https://api.github.com"
  @oauth_base "https://github.com"

  # ── OAuth ────────────────────────────────────────────────────────────

  @doc """
  Build the GitHub OAuth authorization URL. The caller generates and stores
  the state (B-1458 SEC-06): it is the CSRF token of the flow, bound to the
  starting admin's session and consumed at callback.
  """
  def authorize_url(redirect_uri, state) do
    case get_oauth_credentials() do
      {:ok, client_id, _client_secret} ->
        params =
          URI.encode_query(%{
            client_id: client_id,
            redirect_uri: redirect_uri,
            scope: "repo",
            state: state
          })

        {:ok, "#{@oauth_base}/login/oauth/authorize?#{params}"}

      :not_configured ->
        {:error, :github_oauth_not_configured}
    end
  end

  @doc "Check if GitHub OAuth credentials are available (from env or secret store)."
  def configured? do
    match?({:ok, _, _}, get_oauth_credentials())
  end

  @doc "Exchange an OAuth code for an access token."
  def exchange_code_for_token(code) do
    {:ok, client_id, client_secret} = get_oauth_credentials()

    case Req.post(
           "#{@oauth_base}/login/oauth/access_token",
           [
             json: %{
               client_id: client_id,
               client_secret: client_secret,
               code: code
             },
             headers: [{"accept", "application/json"}]
           ] ++ http_opts()
         ) do
      {:ok, %{status: 200, body: %{"access_token" => token} = body}} ->
        warn_if_expiring(body)
        {:ok, token, Map.get(body, "scope", "")}

      {:ok, %{body: %{"error" => error, "error_description" => desc}}} ->
        {:error, "#{error}: #{desc}"}

      {:ok, %{status: status, body: body}} ->
        {:error, "GitHub OAuth failed with status #{status}: #{inspect(body)}"}

      {:error, reason} ->
        {:error, "HTTP error: #{inspect(reason)}"}
    end
  end

  # B-5293: a GitHub App with user-token expiry on answers with `expires_in`
  # (8 h by default). OpsCenter keeps only the access token and cannot renew
  # it, so say so at connect time. Only the lifetime is logged.
  defp warn_if_expiring(%{"expires_in" => seconds}) when is_integer(seconds) do
    require Logger

    Logger.warning(
      "GitHub: the connected token expires in #{seconds} s and OpsCenter cannot renew it. " <>
        "Turn off user-token expiry in the GitHub App's settings, or install it as a GitHub App " <>
        "(installation tokens), then reconnect."
    )
  end

  defp warn_if_expiring(_), do: :ok

  # ── User Info ────────────────────────────────────────────────────────

  @doc "Get the authenticated user's info."
  def get_user(token) do
    api_get(token, "/user")
  end

  # ── Repository address (B-24) ────────────────────────────────────────

  @doc """
  `{:ok, "owner/repo"}` from a project's repo URL on github.com: the ssh
  (`git@github.com:o/r.git`), `ssh://git@github.com/o/r` and https forms, with
  or without `.git` or a trailing slash. `:error` for any other host or shape.
  """
  @spec owner_repo(String.t() | nil) :: {:ok, String.t()} | :error
  def owner_repo(repo) when is_binary(repo) do
    patterns = [
      ~r{\Agit@github\.com:([\w.-]+)/([\w.-]+?)(?:\.git)?/?\z},
      ~r{\Assh://git@github\.com/([\w.-]+)/([\w.-]+?)(?:\.git)?/?\z},
      ~r{\Ahttps?://github\.com/([\w.-]+)/([\w.-]+?)(?:\.git)?/?\z}
    ]

    Enum.find_value(patterns, :error, fn re ->
      case Regex.run(re, String.trim(repo)) do
        [_, owner, name] -> {:ok, owner <> "/" <> name}
        _ -> nil
      end
    end)
  end

  def owner_repo(_), do: :error

  # ── Deploy Keys ──────────────────────────────────────────────────────

  @doc "Add a deploy key to a repository."
  def add_deploy_key(token, owner_repo, title, public_key, read_only \\ true) do
    api_post(token, "/repos/#{owner_repo}/keys", %{
      title: title,
      key: public_key,
      read_only: read_only
    })
  end

  @doc ~s(List a repository's deploy keys. `{:ok, [%{"id" => .., "title" => .., "read_only" => ..}, ...]}`.)
  def list_deploy_keys(token, owner_repo) do
    api_get(token, "/repos/#{owner_repo}/keys?per_page=100")
  end

  @doc "Remove a deploy key from a repository."
  def delete_deploy_key(token, owner_repo, key_id) do
    api_delete(token, "/repos/#{owner_repo}/keys/#{key_id}")
  end

  # ── Webhooks ─────────────────────────────────────────────────────────

  @doc "Create a webhook on a repository."
  def create_webhook(token, owner_repo, webhook_url, webhook_secret, events \\ ["push"]) do
    api_post(token, "/repos/#{owner_repo}/hooks", %{
      name: "web",
      active: true,
      events: events,
      config: %{
        url: webhook_url,
        content_type: "json",
        secret: webhook_secret,
        insecure_ssl: "0"
      }
    })
  end

  @doc "Remove a webhook from a repository."
  def delete_webhook(token, owner_repo, hook_id) do
    api_delete(token, "/repos/#{owner_repo}/hooks/#{hook_id}")
  end

  @doc ~s(B-24: a repository's webhooks. `{:ok, [%{"id" => .., "config" => %{"url" => ..}}, ...]}`.)
  def list_webhooks(token, owner_repo) do
    api_get(token, "/repos/#{owner_repo}/hooks?per_page=100")
  end

  @doc "B-24: point an existing webhook at `webhook_url` with a new secret (push events, active)."
  def update_webhook(token, owner_repo, hook_id, webhook_url, webhook_secret, events \\ ["push"]) do
    api_patch(token, "/repos/#{owner_repo}/hooks/#{hook_id}", %{
      active: true,
      events: events,
      config: %{
        url: webhook_url,
        content_type: "json",
        secret: webhook_secret,
        insecure_ssl: "0"
      }
    })
  end

  # ── Branch Protection (B-468) ────────────────────────────────────────

  @doc """
  Set branch protection on a branch.

  Used to fence write-enabled deploy keys (the coding-agent service, B-468): a GitHub deploy
  key cannot be branch-scoped, so a write key can push any branch. Protecting
  `main` with "require a pull request before merging" blocks a **non-admin**
  actor (the deploy key) from pushing `main` directly, while `enforce_admins:
  false` lets a repo admin (the human maintainer) still push `main` directly —
  so the fleet's push-to-main deploy trigger is preserved and only the agent is
  fenced.

  Options (all have safe defaults):
    * `:required_approving_review_count` — default `0` (require a PR, but no
      approval needed — correct for a solo maintainer who self-merges).
    * `:enforce_admins` — default `false` (admins bypass; only the deploy key
      is fenced).
    * `:allow_force_pushes` — default `false`.
    * `:allow_deletions` — default `false`.

  Returns `{:ok, protection}` | `{:error, reason}`. Idempotent — a repeat PUT
  with the same body returns the same 200 protection object.
  """
  def set_branch_protection(token, owner_repo, branch \\ "main", opts \\ []) do
    body = %{
      required_status_checks: nil,
      enforce_admins: Keyword.get(opts, :enforce_admins, false),
      required_pull_request_reviews: %{
        required_approving_review_count: Keyword.get(opts, :required_approving_review_count, 0)
      },
      restrictions: nil,
      allow_force_pushes: Keyword.get(opts, :allow_force_pushes, false),
      allow_deletions: Keyword.get(opts, :allow_deletions, false)
    }

    api_put(token, "/repos/#{owner_repo}/branches/#{branch}/protection", body)
  end

  @doc "Read branch protection for a branch. `{:ok, protection}` | `{:error, {404, _}}` when unprotected."
  def get_branch_protection(token, owner_repo, branch \\ "main") do
    api_get(token, "/repos/#{owner_repo}/branches/#{branch}/protection")
  end

  @doc "Remove branch protection from a branch."
  def delete_branch_protection(token, owner_repo, branch \\ "main") do
    api_delete(token, "/repos/#{owner_repo}/branches/#{branch}/protection")
  end

  # ── Repositories ─────────────────────────────────────────────────────

  @doc "List repositories accessible to the authenticated user."
  def list_repos(token, opts \\ []) do
    per_page = Keyword.get(opts, :per_page, 100)
    api_get(token, "/user/repos?per_page=#{per_page}&sort=updated")
  end

  # ── Branch Head (B-064) ──────────────────────────────────────────────

  @doc "Fetch the latest commit SHA on a branch. Returns {:ok, sha} | {:error, reason}."
  def get_branch_head(token, owner_repo, branch) do
    case api_get(token, "/repos/#{owner_repo}/git/ref/heads/#{branch}") do
      {:ok, %{"object" => %{"sha" => sha}}} -> {:ok, sha}
      {:ok, body} -> {:error, {:unexpected_shape, body}}
      {:error, _} = err -> err
    end
  end

  # ── Private ──────────────────────────────────────────────────────────

  defp api_get(token, path) do
    case Req.get("#{@api_base}#{path}", [headers: auth_headers(token)] ++ http_opts()) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error, {status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp api_post(token, path, body) do
    case Req.post(
           "#{@api_base}#{path}",
           [json: body, headers: auth_headers(token)] ++ http_opts()
         ) do
      {:ok, %{status: status, body: resp_body}} when status in 200..201 ->
        {:ok, resp_body}

      {:ok, %{status: 422, body: %{"errors" => [%{"message" => msg} | _]}}} ->
        # GitHub returns 422 for "key already exists" etc.
        {:error, {:already_exists, msg}}

      {:ok, %{status: status, body: resp_body}} ->
        {:error, {status, resp_body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp api_put(token, path, body) do
    case Req.put("#{@api_base}#{path}", [json: body, headers: auth_headers(token)] ++ http_opts()) do
      {:ok, %{status: status, body: resp_body}} when status in 200..201 ->
        {:ok, resp_body}

      {:ok, %{status: status, body: resp_body}} ->
        {:error, {status, resp_body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp api_patch(token, path, body) do
    case Req.patch(
           "#{@api_base}#{path}",
           [json: body, headers: auth_headers(token)] ++ http_opts()
         ) do
      {:ok, %{status: status, body: resp_body}} when status in 200..299 ->
        {:ok, resp_body}

      {:ok, %{status: status, body: resp_body}} ->
        {:error, {status, resp_body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # B-24: extra Req options (the Req.Test plug in tests).
  defp http_opts, do: Application.get_env(:ops_center, :github_http_opts, [])

  defp api_delete(token, path) do
    case Req.delete("#{@api_base}#{path}", [headers: auth_headers(token)] ++ http_opts()) do
      {:ok, %{status: status}} when status in [204, 404] ->
        :ok

      {:ok, %{status: status, body: body}} ->
        {:error, {status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp auth_headers(token) do
    [
      {"authorization", "Bearer #{token}"},
      {"accept", "application/vnd.github+json"},
      {"x-github-api-version", "2022-11-28"}
    ]
  end

  @doc """
  Resolves GitHub OAuth credentials from environment config OR the Secret store.
  Returns {:ok, client_id, client_secret} or :not_configured.
  """
  def get_oauth_credentials do
    # First try Application config (set from env vars at boot)
    config = Application.get_env(:ops_center, __MODULE__, [])
    env_client_id = Keyword.get(config, :client_id)
    env_client_secret = Keyword.get(config, :client_secret)

    if env_client_id && env_client_secret do
      {:ok, env_client_id, env_client_secret}
    else
      # Fall back to the Secret store (ContainerBindings)
      with {:ok, client_id} <- load_secret("github", "GITHUB_CLIENT_ID"),
           {:ok, client_secret} <- load_secret("github", "GITHUB_CLIENT_SECRET") do
        {:ok, client_id, client_secret}
      else
        _ -> :not_configured
      end
    end
  end

  defp load_secret(service, key) do
    alias OpsCenter.Domain.Secret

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
end

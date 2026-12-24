defmodule OpsCenter.Infrastructure.GitHubToken do
  @moduledoc """
  B-5293: the one place OpsCenter gets a GitHub token from.

  * **App mode**: the vault holds `github/app_id`, `github/app_private_key` and
    `github/app_installation_id`. A one-hour installation token is minted from
    the app's private key (an RS256 JWT, then `POST
    /app/installations/{id}/access_tokens`) and cached on this node until five
    minutes before it expires. The token belongs to the app's installation, not
    to a person. Minting on several nodes at once is harmless.
  * **OAuth mode**: the stored user token `github/access_token`, as before.

  When app mode is configured but minting fails, the alert is raised and the
  OAuth token is used if one is stored.

  A token GitHub refuses is reported with `rejected/2`: the cached token is
  dropped and `GithubTokenRejected` is raised. No token or key is ever logged
  or put in a finding.
  """

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubClient
  alias OpsCenter.Monitoring.Rules.GithubTokenRejected

  require Logger

  @api "https://api.github.com"
  @token_key {__MODULE__, :installation_token}
  @status_key {__MODULE__, :status}
  # re-mint this long before the token's own expiry
  @refresh_margin_s 300
  # B-54: how long the installation's granted permissions are trusted
  @granted_key {__MODULE__, :granted}
  @granted_ttl_s 300
  @status_ttl_ms to_timeout(minute: 5)
  # B-54: what a narrow token for the Agents add-on may ask for
  # (permission => allowed levels); GitHub's metadata permission is read-only
  @scoped_permissions %{
    "contents" => ~w(read write),
    "pull_requests" => ~w(read write),
    "statuses" => ~w(read write),
    "checks" => ~w(read),
    "metadata" => ~w(read)
  }

  @type mode :: :app | :oauth | :none

  @doc "How OpsCenter reaches GitHub, from what is stored. No request."
  @spec mode() :: mode()
  def mode do
    cond do
      match?({:ok, _}, app_credentials()) -> :app
      match?({:ok, _}, load("access_token")) -> :oauth
      true -> :none
    end
  end

  @doc """
  A token for GitHub's API: `{:ok, token}` or `{:error, :not_connected}`, or
  `{:error, {:mint_failed, reason}}` when app mode cannot mint and no OAuth
  token is stored.
  """
  @spec get() :: {:ok, String.t()} | {:error, term()}
  def get do
    case app_credentials() do
      {:ok, creds} ->
        case installation_token(creds) do
          {:ok, token} ->
            {:ok, token}

          {:error, reason} ->
            report(:token_mint, status_of(reason), :app)
            oauth_or({:error, {:mint_failed, reason}})
        end

      :error ->
        oauth_or({:error, :not_connected})
    end
  end

  @doc """
  GitHub refused a token from `get/0` (`status`, usually 401) while `source`
  was using it: drop the cached token and raise the alert.
  """
  @spec rejected(atom(), pos_integer()) :: :ok
  def rejected(source, status) do
    reset_cache()
    report(source, status, mode())
  end

  @doc """
  Whether GitHub accepts the credential, checked with one cheap request and
  cached for five minutes: `%{mode: mode, ok?: true | false | nil}` (`nil` when
  nothing is stored or GitHub could not be reached).
  """
  @spec status() :: %{mode: mode(), ok?: boolean() | nil}
  def status do
    mode = mode()
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@status_key, nil) do
      {at, ^mode, status} when now - at < @status_ttl_ms ->
        status

      _ ->
        status = %{mode: mode, ok?: check(mode)}
        :persistent_term.put(@status_key, {now, mode, status})
        status
    end
  end

  @doc """
  B-54: a token for ONE repository (`"owner/name"`) with only `permissions`
  (`%{"statuses" => "write"}`), minted from OpsCenter's GitHub App for the
  Agents add-on. GitHub enforces the narrowing (`repositories` and
  `permissions` on `access_tokens`), so the token can't do more even if it
  leaks.

  Refused before GitHub: a malformed repo (`:bad_repo`), an owner other than
  the installation's account (`:repo_not_in_installation`), a repo no
  project uses (`:repo_not_managed`: the holder can't reach repos OpsCenter
  doesn't manage, even when the App is installed on all of them), a
  permission outside #{inspect(Map.keys(@scoped_permissions))}
  (`{:permission_not_allowed, p}`), a level that permission doesn't take
  (`{:bad_permission_level, p}`; metadata is read only), none at all
  (`:no_permissions`). OAuth mode can't narrow a token (`:not_app_mode`).

  Cached per (repo, permissions) until five minutes before expiry. Never
  logs the token.
  """
  @spec scoped(String.t(), map()) ::
          {:ok, %{token: String.t(), expires_at: DateTime.t()}} | {:error, term()}
  def scoped(repo, permissions) when is_map(permissions) do
    with {:ok, owner, name} <- parse_repo(repo),
         {:ok, perms} <- check_permissions(permissions),
         {:ok, creds} <- scoped_credentials(),
         :ok <- same_account(owner, creds.account),
         :ok <- managed(owner, name),
         :ok <- granted(creds, perms) do
      scoped_token(creds, name, perms)
    end
  end

  def scoped(_repo, _permissions), do: {:error, :no_permissions}

  @doc false
  # Tests and rejected/2: forget the cached tokens and status.
  def reset_cache do
    :persistent_term.erase(@token_key)
    :persistent_term.erase(@status_key)
    :persistent_term.erase(@granted_key)

    for {{__MODULE__, :scoped, _} = key, _} <- :persistent_term.get(),
        do: :persistent_term.erase(key)

    :ok
  end

  @doc """
  The JWT GitHub expects from an app: RS256, `iat` a minute in the past (clock
  drift), `exp` nine minutes ahead (GitHub allows ten), `iss` the app id.
  """
  @spec jwt(String.t(), String.t(), integer()) :: String.t()
  def jwt(app_id, pem, now \\ System.system_time(:second)) do
    header = encode(%{"alg" => "RS256", "typ" => "JWT"})
    claims = encode(%{"iat" => now - 60, "exp" => now + 540, "iss" => issuer(app_id)})
    input = header <> "." <> claims
    [entry | _] = :public_key.pem_decode(pem)
    key = :public_key.pem_entry_decode(entry)
    input <> "." <> Base.url_encode64(:public_key.sign(input, :sha256, key), padding: false)
  end

  # ── app mode ───────────────────────────────────────────────────────────────

  defp app_credentials do
    with {:ok, app_id} <- load("app_id"),
         {:ok, pem} <- load("app_private_key"),
         {:ok, installation_id} <- load("app_installation_id") do
      {:ok, %{app_id: String.trim(app_id), pem: pem, installation_id: String.trim(installation_id)}}
    else
      _ -> :error
    end
  end

  defp installation_token(creds) do
    fingerprint = :crypto.hash(:sha256, [creds.app_id, 0, creds.installation_id, 0, creds.pem])
    now = System.system_time(:second)

    case :persistent_term.get(@token_key, nil) do
      {^fingerprint, token, expires_at} when expires_at - now > @refresh_margin_s ->
        {:ok, token}

      _ ->
        with {:ok, token, expires_at} <- mint(creds) do
          :persistent_term.put(@token_key, {fingerprint, token, expires_at})
          {:ok, token}
        end
    end
  end

  defp mint(creds, body \\ nil) do
    jwt = jwt(creds.app_id, creds.pem)

    case Req.post(
           [
             url: "#{@api}/app/installations/#{URI.encode(creds.installation_id)}/access_tokens",
             headers: headers(jwt)
           ] ++ if(body, do: [json: body], else: []) ++ http_opts()
         ) do
      {:ok, %{status: 201, body: %{"token" => token, "expires_at" => expires_at}}} ->
        case DateTime.from_iso8601(expires_at) do
          {:ok, at, _} -> {:ok, token, DateTime.to_unix(at)}
          _ -> {:error, :bad_expiry}
        end

      {:ok, %{status: status}} ->
        {:error, {:http, status}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    # a malformed private key; never include it in the reason
    e in [MatchError, ArgumentError, ErlangError] -> {:error, {:bad_private_key, e.__struct__}}
  end

  # ── scoped tokens (B-54) ───────────────────────────────────────────────────

  defp parse_repo(repo) when is_binary(repo) do
    case String.split(repo, "/") do
      [owner, name] ->
        if Regex.match?(~r/\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})\z/, owner) and
             Regex.match?(~r/\A[A-Za-z0-9._-]{1,100}\z/, name) and name not in [".", ".."],
           do: {:ok, owner, name},
           else: {:error, :bad_repo}

      _ ->
        {:error, :bad_repo}
    end
  end

  defp parse_repo(_), do: {:error, :bad_repo}

  defp check_permissions(perms) when map_size(perms) == 0, do: {:error, :no_permissions}

  defp check_permissions(perms) do
    Enum.reduce_while(perms, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      k = to_string(k)

      case Map.fetch(@scoped_permissions, k) do
        :error ->
          {:halt, {:error, {:permission_not_allowed, k}}}

        {:ok, levels} ->
          if v in levels,
            do: {:cont, {:ok, Map.put(acc, k, v)}},
            else: {:halt, {:error, {:bad_permission_level, k}}}
      end
    end)
  end

  defp scoped_credentials do
    case app_credentials() do
      {:ok, creds} ->
        case load("app_account") do
          {:ok, account} -> {:ok, Map.put(creds, :account, String.trim(account))}
          :error -> {:error, :installation_account_unknown}
        end

      :error ->
        {:error, :not_app_mode}
    end
  end

  defp same_account(owner, account) do
    if String.downcase(owner) == String.downcase(account),
      do: :ok,
      else: {:error, :repo_not_in_installation}
  end

  # B-54 review: only a repo some project points at (the same github.com
  # normalising as B-24's GitHubClient.owner_repo/1).
  defp managed(owner, name) do
    wanted = String.downcase(owner <> "/" <> name)

    managed? =
      case Ash.read(OpsCenter.Domain.Project, authorize?: false) do
        {:ok, projects} -> Enum.any?(projects, &(project_repo(&1) == wanted))
        _ -> false
      end

    if managed?, do: :ok, else: {:error, :repo_not_managed}
  end

  defp project_repo(project) do
    case GitHubClient.owner_repo(project.repo) do
      {:ok, owner_repo} -> String.downcase(owner_repo)
      :error -> nil
    end
  end

  # B-54: a permission the installation hasn't granted is named before GitHub
  # refuses the mint with a bare 422. Unknown (GitHub unreachable) lets the mint
  # decide: GitHub stays the authority.
  defp granted(creds, perms) do
    case installation_permissions(creds) do
      {:ok, granted} ->
        case Enum.find(Enum.sort(perms), fn {k, v} ->
               not OpsCenter.Infrastructure.GitHubApp.covers?(granted[k], v)
             end) do
          nil -> :ok
          {k, _} -> {:error, {:permission_not_granted, k}}
        end

      :unknown ->
        :ok
    end
  end

  defp installation_permissions(creds) do
    fingerprint = :crypto.hash(:sha256, [creds.app_id, 0, creds.installation_id, 0, creds.pem])
    now = System.system_time(:second)

    case :persistent_term.get(@granted_key, nil) do
      {^fingerprint, granted, at} when now - at < @granted_ttl_s ->
        {:ok, granted}

      _ ->
        jwt = jwt(creds.app_id, creds.pem)
        url = "#{@api}/app/installations/#{creds.installation_id}"

        case Req.get([url: url, headers: headers(jwt)] ++ http_opts()) do
          {:ok, %{status: 200, body: %{"permissions" => %{} = granted}}} ->
            :persistent_term.put(@granted_key, {fingerprint, granted, now})
            {:ok, granted}

          _ ->
            :unknown
        end
    end
  end

  defp scoped_token(creds, name, perms) do
    fingerprint = :crypto.hash(:sha256, [creds.app_id, 0, creds.installation_id, 0, creds.pem])
    key = {__MODULE__, :scoped, {String.downcase(name), Enum.sort(perms)}}
    now = System.system_time(:second)

    case :persistent_term.get(key, nil) do
      {^fingerprint, token, expires_at} when expires_at - now > @refresh_margin_s ->
        {:ok, %{token: token, expires_at: DateTime.from_unix!(expires_at)}}

      _ ->
        with {:ok, token, expires_at} <-
               mint(creds, %{"repositories" => [name], "permissions" => perms}) do
          :persistent_term.put(key, {fingerprint, token, expires_at})
          {:ok, %{token: token, expires_at: DateTime.from_unix!(expires_at)}}
        end
    end
  end

  # ── status ─────────────────────────────────────────────────────────────────

  defp check(:none), do: nil

  defp check(mode) do
    case get() do
      {:ok, token} ->
        path = if mode == :app, do: "/installation/repositories?per_page=1", else: "/user"

        case Req.get([url: @api <> path, headers: headers(token)] ++ http_opts()) do
          {:ok, %{status: 200}} ->
            true

          {:ok, %{status: 401}} ->
            rejected(:settings, 401)
            false

          _ ->
            nil
        end

      _ ->
        false
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  defp oauth_or(fallback) do
    case load("access_token") do
      {:ok, token} -> {:ok, token}
      _ -> fallback
    end
  end

  defp report(source, status, mode) do
    Logger.warning("GitHub refused OpsCenter's #{mode} credential (#{inspect(status)}) for #{source}")

    finding = GithubTokenRejected.finding(status, source: source, mode: mode)
    reporter = Application.get_env(:ops_center, :github_token_report, &submit/1)
    reporter.([finding])
    :ok
  end

  defp submit(findings), do: OpsCenter.Monitoring.AlertManager.submit_findings(findings)

  defp status_of({:http, status}), do: status
  defp status_of(_), do: nil

  defp load(key) do
    case Secret.get_by_service_and_key("github", key, authorize?: false, not_found_error?: false) do
      {:ok, %{encrypted_value: enc, is_active: true}} when not is_nil(enc) ->
        case OpsCenter.Vault.decrypt(enc) do
          {:ok, value} when is_binary(value) and value != "" -> {:ok, value}
          _ -> :error
        end

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp issuer(app_id) do
    case Integer.parse(app_id) do
      {n, ""} -> n
      # a client id (Iv…) is accepted as the issuer too
      _ -> app_id
    end
  end

  defp encode(map), do: map |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp headers(bearer) do
    [
      {"authorization", "Bearer #{bearer}"},
      {"accept", "application/vnd.github+json"},
      {"x-github-api-version", "2022-11-28"},
      {"user-agent", "opscenter"}
    ]
  end

  defp http_opts, do: Application.get_env(:ops_center, :github_http_opts, [])
end

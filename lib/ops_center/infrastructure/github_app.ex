defmodule OpsCenter.Infrastructure.GitHubApp do
  @moduledoc """
  B-5294: OpsCenter's own GitHub App, registered from a manifest.

  The flow (`OpsCenterWeb.GitHubAppController`): an admin posts `manifest/2`
  to GitHub's new-app page, confirms there, GitHub redirects back with a
  one-time code, `convert/1` swaps it for the app's credentials and stores
  them in the vault (service `github`), and once the app is installed on an
  organisation `adopt_installation/1` records the installation. From then on
  `GitHubToken` mints installation tokens (B-5293). No secret is copied by
  hand and none is logged.

  One app per OpsCenter installation: a shared app would put the same private
  key in every installation.
  """

  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.GitHubToken

  require Logger

  @api "https://api.github.com"
  @web "https://github.com"
  # GitHub's limit for an app name
  @name_max 34

  # every value convert/1 and adopt_installation/1 store
  @keys ~w(app_id app_slug app_owner app_client_id app_client_secret app_webhook_secret
           app_private_key app_installation_id app_account)

  # Least privilege for core itself (docs/github-app.md "What the app may do").
  @base_permissions %{
    "contents" => "read",
    "metadata" => "read",
    "administration" => "write",
    "repository_hooks" => "write",
    "issues" => "write"
  }

  # B-54: the Agents add-on's narrow tokens (POST /api/internal/github-token)
  # push branches, open and merge pull requests, post commit statuses, and read
  # check runs as merge evidence.
  @agents_permissions %{
    "contents" => "write",
    "pull_requests" => "write",
    "statuses" => "write",
    "checks" => "read"
  }

  @levels %{"read" => 1, "write" => 2, "admin" => 3}

  @doc """
  B-54: the permissions this OpsCenter's App should have. Core's own set, plus
  contents, pull requests and statuses at write and checks at read while the
  Agents add-on is enabled (`OpsCenter.Addons.list/0`).
  """
  @spec permissions() :: %{String.t() => String.t()}
  def permissions do
    if agents_addon?(),
      do: Map.merge(@base_permissions, @agents_permissions),
      else: @base_permissions
  end

  @doc "Whether a granted level (`nil` for none) covers a wanted one: none < read < write."
  @spec covers?(String.t() | nil, String.t()) :: boolean()
  def covers?(granted, wanted), do: Map.get(@levels, granted, 0) >= Map.get(@levels, wanted, 99)

  @doc """
  B-54: what stands between `permissions/0` and the installation, read from
  GitHub with the App's JWT (no request is made without an installed App).

  * `:ok`: everything wanted is granted.
  * `{:update_app, missing, url}`: the App doesn't ask for `missing` yet; its
    owner adds them on the App's permissions page `url`. GitHub has no API for
    this.
  * `{:accept, missing, url}`: the App asks, but the installation's owner
    hasn't accepted yet, on the installation page `url`.
  * `{:error, reason}`.

  `missing` is a sorted list of `{permission, wanted_level}`.
  """
  @spec permission_status() ::
          :ok | {:update_app | :accept, [{String.t(), String.t()}], String.t()} | {:error, term()}
  def permission_status do
    wanted = permissions()

    with {:ok, app_id, pem} <- app_key(),
         {:ok, installation_id} <- installed_id(),
         jwt = GitHubToken.jwt(app_id, pem),
         {:ok, app} <- get_json("/app", jwt),
         {:ok, inst} <- get_json("/app/installations/#{installation_id}", jwt) do
      case {missing(wanted, app["permissions"]), missing(wanted, inst["permissions"])} do
        {[], []} ->
          :ok

        {[], missing} ->
          {:accept, missing, inst["html_url"] || installation_url(app, installation_id)}

        {missing, _} ->
          {:update_app, missing, app_permissions_url(app)}
      end
    end
  rescue
    e in [MatchError, ArgumentError, ErlangError] -> {:error, {:bad_private_key, e.__struct__}}
  end

  @doc "The manifest for this OpsCenter at `base_url` (`https://host`)."
  @spec manifest(String.t(), String.t()) :: map()
  def manifest(base_url, name) do
    base = String.trim_trailing(base_url, "/")

    %{
      "name" => name |> String.trim() |> String.slice(0, @name_max),
      "url" => base,
      "hook_attributes" => %{"url" => base <> "/api/webhooks/github", "active" => true},
      "redirect_url" => base <> "/auth/github/app/created",
      "setup_url" => base <> "/auth/github/app/installed",
      "setup_on_update" => true,
      "public" => false,
      "default_permissions" => permissions(),
      "default_events" => ["push"]
    }
  end

  @doc "GitHub's new-app page for an organisation, or for the signed-in user."
  @spec new_app_url(String.t() | nil) :: {:ok, String.t()} | {:error, :bad_org}
  def new_app_url(org) when org in [nil, ""], do: {:ok, @web <> "/settings/apps/new"}

  def new_app_url(org) do
    if Regex.match?(~r/\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})\z/, org),
      do: {:ok, "#{@web}/organizations/#{org}/settings/apps/new"},
      else: {:error, :bad_org}
  end

  @doc "The app's install page."
  @spec install_url(String.t()) :: String.t()
  def install_url(slug), do: "#{@web}/apps/#{URI.encode(slug)}/installations/new"

  @doc """
  Swap the one-time `code` GitHub sent back for the app's credentials and store
  them. `{:ok, %{slug: slug, owner: login}}`.
  """
  @spec convert(String.t()) :: {:ok, map()} | {:error, term()}
  def convert(code) when is_binary(code) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{1,128}\z/, code) do
      case Req.post([url: "#{@api}/app-manifests/#{code}/conversions", headers: headers()] ++ http_opts()) do
        {:ok, %{status: 201, body: %{"id" => id, "slug" => slug, "pem" => pem} = body}} ->
          owner = get_in(body, ["owner", "login"])

          values = [
            {"app_id", to_string(id)},
            {"app_slug", slug},
            {"app_owner", owner},
            {"app_client_id", body["client_id"]},
            {"app_client_secret", body["client_secret"]},
            {"app_webhook_secret", body["webhook_secret"]},
            {"app_private_key", pem}
          ]

          # a new app: forget any installation of an earlier one
          forget(["app_installation_id", "app_account"])

          with :ok <- store(values) do
            GitHubToken.reset_cache()
            Logger.info("GitHub App #{slug} registered (owner #{owner || "user"})")
            {:ok, %{slug: slug, owner: owner}}
          end

        {:ok, %{status: status}} ->
          {:error, {:http, status}}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :bad_code}
    end
  end

  def convert(_), do: {:error, :bad_code}

  @doc """
  Record the app's installation. GitHub's list of this app's installations is
  the authority: `id` must be in it (as GitHub names it on the setup
  redirect); without an id the only installation is taken.
  """
  @spec adopt_installation(String.t() | nil) :: {:ok, map()} | {:error, term()}
  def adopt_installation(id) do
    with {:ok, app_id, pem} <- app_key(),
         {:ok, installations} <- list_installations(app_id, pem),
         {:ok, inst} <- pick(installations, id, app_id) do
      installation_id = to_string(inst["id"])
      account = get_in(inst, ["account", "login"])

      with :ok <- store([{"app_installation_id", installation_id}, {"app_account", account}]) do
        GitHubToken.reset_cache()
        Logger.info("GitHub App installation #{installation_id} adopted (#{account})")
        {:ok, %{installation_id: installation_id, account: account}}
      end
    end
  end

  @doc """
  B-5295: whether the app's webhook delivers pushes (installed, with its
  webhook secret stored), so per-repo hooks are not needed.
  """
  @spec delivers_pushes?() :: boolean()
  def delivers_pushes? do
    match?({:ok, _}, load("app_webhook_secret")) and match?({:ok, _}, load("app_installation_id"))
  end

  @doc """
  B-5295: GitHub reported installation `id` removed or suspended. When it is the
  stored one, forget it and raise `github_token_rejected` (source
  `installation`). Returns whether it was ours.
  """
  @spec forget_installation(integer() | String.t()) :: boolean()
  def forget_installation(id) do
    case load("app_installation_id") do
      {:ok, stored} when is_binary(stored) ->
        if String.trim(stored) == to_string(id) do
          forget(["app_installation_id", "app_account"])
          GitHubToken.rejected(:installation, 401)
          Logger.warning("GitHub App installation #{id} was removed on GitHub; forgotten")
          true
        else
          false
        end

      _ ->
        false
    end
  end

  @doc "What Settings shows about the app (no secret), or nil without one."
  @spec info() :: map() | nil
  def info do
    case load("app_slug") do
      {:ok, slug} ->
        account = ok_or_nil(load("app_account"))

        %{
          slug: slug,
          owner: ok_or_nil(load("app_owner")),
          account: account,
          installed?: match?({:ok, _}, load("app_installation_id"))
        }

      _ ->
        nil
    end
  end

  @doc "Forget every app credential. Deleting the app on GitHub is a person's job."
  @spec remove() :: :ok
  def remove do
    forget(@keys)
    GitHubToken.reset_cache()
    :ok
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  defp app_key do
    with {:ok, app_id} <- load("app_id"),
         {:ok, pem} <- load("app_private_key") do
      {:ok, String.trim(app_id), pem}
    else
      _ -> {:error, :no_app}
    end
  end

  defp list_installations(app_id, pem) do
    jwt = GitHubToken.jwt(app_id, pem)

    case Req.get([url: "#{@api}/app/installations?per_page=100", headers: headers(jwt)] ++ http_opts()) do
      {:ok, %{status: 200, body: list}} when is_list(list) -> {:ok, list}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e in [MatchError, ArgumentError, ErlangError] -> {:error, {:bad_private_key, e.__struct__}}
  end

  defp agents_addon?, do: Enum.any?(OpsCenter.Addons.list(), &(&1.slug == "agents"))

  defp installed_id do
    case load("app_installation_id") do
      {:ok, id} -> {:ok, String.trim(id)}
      :error -> {:error, :not_installed}
    end
  end

  defp get_json(path, jwt) do
    case Req.get([url: @api <> path, headers: headers(jwt)] ++ http_opts()) do
      {:ok, %{status: 200, body: %{} = body}} -> {:ok, body}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp missing(wanted, granted) do
    granted = if is_map(granted), do: granted, else: %{}

    wanted
    |> Enum.reject(fn {k, v} -> covers?(granted[k], v) end)
    |> Enum.sort()
  end

  defp app_permissions_url(%{"slug" => slug} = app) do
    case app["owner"] do
      %{"type" => "Organization", "login" => org} ->
        "#{@web}/organizations/#{URI.encode(org)}/settings/apps/#{URI.encode(slug)}/permissions"

      _ ->
        "#{@web}/settings/apps/#{URI.encode(slug)}/permissions"
    end
  end

  defp installation_url(app, id) do
    case app["owner"] do
      %{"type" => "Organization", "login" => org} ->
        "#{@web}/organizations/#{URI.encode(org)}/settings/installations/#{id}"

      _ ->
        "#{@web}/settings/installations/#{id}"
    end
  end

  defp pick(installations, id, app_id) do
    ours = Enum.filter(installations, &(to_string(&1["app_id"]) == app_id))

    case {id, ours} do
      {id, _} when id in [nil, ""] and length(ours) == 1 -> {:ok, hd(ours)}
      {id, _} when id in [nil, ""] -> {:error, {:installations, length(ours)}}
      {id, _} -> ours |> Enum.find(&(to_string(&1["id"]) == to_string(id))) |> found()
    end
  end

  defp found(nil), do: {:error, :unknown_installation}
  defp found(inst), do: {:ok, inst}

  defp store(values) do
    Enum.reduce_while(values, :ok, fn
      {_key, nil}, :ok ->
        {:cont, :ok}

      {key, value}, :ok ->
        # authz: admin-only callers (controller, Settings); integration secret
        case Secret.set_secret("github", key, value, "GitHub App (B-5294)", authorize?: false) do
          :ok -> {:cont, :ok}
          {:ok, _} -> {:cont, :ok}
          _ -> {:halt, {:error, {:store_failed, key}}}
        end
    end)
  end

  defp forget(keys) do
    for key <- keys do
      case Secret.get_by_service_and_key("github", key,
             authorize?: false,
             not_found_error?: false
           ) do
        # authz: admin-only callers; integration secret has no project owner
        {:ok, %{} = secret} -> Ash.destroy(secret, authorize?: false)
        _ -> :ok
      end
    end

    :ok
  end

  defp load(key) do
    case Secret.get_by_service_and_key("github", key, authorize?: false, not_found_error?: false) do
      {:ok, %{encrypted_value: enc, is_active: true}} when not is_nil(enc) ->
        case OpsCenter.Vault.decrypt(enc) do
          {:ok, v} when is_binary(v) and v != "" -> {:ok, v}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp ok_or_nil({:ok, v}), do: v
  defp ok_or_nil(_), do: nil

  defp headers(bearer \\ nil) do
    base = [
      {"accept", "application/vnd.github+json"},
      {"x-github-api-version", "2022-11-28"},
      {"user-agent", "opscenter"}
    ]

    if bearer, do: [{"authorization", "Bearer #{bearer}"} | base], else: base
  end

  defp http_opts, do: Application.get_env(:ops_center, :github_http_opts, [])
end

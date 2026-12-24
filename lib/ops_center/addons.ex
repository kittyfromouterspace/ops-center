defmodule OpsCenter.Addons do
  @moduledoc """
  The add-on registry (B-5059, epic B-5056 "Agents").

  An add-on is a separate service that ops center's edge serves under a path
  (the Agents add-on at `/agents`). It is registered as an
  `OpsCenter.Domain.Addon` and describes itself with a manifest at
  `<base_url>/api/addon/manifest`, fetched with the add-on's bearer from the
  secret store.

  ## Manifest contract, version 1

      {"slug": "agents", "name": "Agents", "version": "1.0.0",
       "contract_version": 1, "mount_path": "/agents",
       "capabilities": ["ui", "approvals", "pulse"],
       "nav": [{"label": "Overview", "path": "/", "min_role": "admin",
                "icon": "hero-cpu-chip"}]}

  `min_role` is `admin`, `user` or `mission_user`. `icon` is optional and one
  of a fixed set of heroicon names (see `@icons`); others are ignored.

  ## Environment fallback

  With `CODING_AGENT_URL` set and no registry entry named `agents`, the
  environment is an implicit `agents` entry (bearer `CODING_AGENT_TOKEN`), so
  installs configured before the registry keep working.

  ## Health

  `refresh/0` fetches every manifest and caches the outcome. The
  `OpsCenter.Addons.Monitor` refreshes every 60 s. Rendering reads only the
  cache and never calls an add-on.
  """

  alias OpsCenter.Domain.Addon
  alias OpsCenter.Domain.Secret

  require Ash.Query
  require Logger

  @contract_versions [1]
  @capabilities %{"ui" => :ui, "approvals" => :approvals, "pulse" => :pulse}
  @roles %{"admin" => :admin, "user" => :user, "mission_user" => :mission_user}
  @rank %{admin: 3, user: 2, mission_user: 1}
  # --- entries ----------------------------------------------------------------
  @cache {__MODULE__, :status}
  @secret_service "addons"
  @timeout_ms 3_000

  # Icons a manifest may name. Tailwind only builds the classes it finds in
  # the source, so the set is spelled out here; anything else falls back to
  # the puzzle piece.
  @icons ~w(hero-home hero-play hero-folder hero-user-group hero-chart-bar
            hero-cpu-chip hero-sparkles hero-bolt hero-cog-6-tooth hero-puzzle-piece)

  @type entry :: %{
          slug: String.t(),
          name: String.t(),
          base_url: String.t(),
          token: String.t() | nil,
          enabled: boolean(),
          source: :registry | :env,
          id: String.t() | nil
        }

  @doc "Enabled add-ons, plus the implicit `agents` entry from the environment."
  @spec list() :: [entry()]
  def list, do: Enum.filter(all(), & &1.enabled)

  @doc "Every entry, disabled ones included (the settings page)."
  @spec all() :: [entry()]
  def all do
    registry = Enum.map(registry_rows(), &from_row/1)

    if Enum.any?(registry, &(&1.slug == "agents")) do
      registry
    else
      env_entry() ++ registry
    end
  end

  @doc "The enabled entry with this slug, or nil."
  @spec entry(String.t()) :: entry() | nil
  def entry(slug), do: Enum.find(list(), &(&1.slug == slug))

  defp registry_rows do
    case Addon.list_addons(authorize?: false) do
      {:ok, rows} -> Enum.sort_by(rows, & &1.slug)
      _ -> []
    end
  rescue
    # No database (boot, a process outside the sandbox): the environment
    # entry still works.
    _ -> []
  catch
    # A connection whose holder is gone exits rather than raising (seen in
    # the gate: DBConnection.Holder.checkout "no process").
    :exit, _ -> []
  end

  defp from_row(%Addon{} = a) do
    %{
      id: a.id,
      slug: a.slug,
      name: a.name,
      base_url: String.trim_trailing(a.base_url, "/"),
      token: token(a.credential_key),
      enabled: a.enabled,
      edge_project: a.edge_project,
      source: :registry
    }
  end

  defp env_entry do
    case Application.get_env(:ops_center, :coding_agent_url) do
      url when is_binary(url) and url != "" ->
        token =
          case Application.get_env(:ops_center, :coding_agent_token) do
            t when is_binary(t) and t != "" -> t
            _ -> nil
          end

        [
          %{
            id: nil,
            slug: "agents",
            name: "Agents",
            base_url: String.trim_trailing(url, "/"),
            token: token,
            enabled: true,
            edge_project: string(Application.get_env(:ops_center, :coding_agent_edge_project)),
            source: :env
          }
        ]

      _ ->
        []
    end
  end

  defp token(nil), do: nil

  defp token(key) do
    case Secret.get_by_service_and_key(@secret_service, key,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{encrypted_value: enc, is_active: true}} when is_binary(enc) ->
        case OpsCenter.Vault.decrypt(enc) do
          {:ok, value} -> value
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc """
  Register an add-on. `token` goes to the secret store (service `addons`,
  key `<SLUG>_TOKEN`); the entry only names it.
  """
  @spec create(map(), map()) :: {:ok, Addon.t()} | {:error, String.t()}
  def create(attrs, actor) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    slug = attrs["slug"] || ""
    key = credential_key(slug)
    token = attrs["token"]

    params = %{
      slug: slug,
      name: attrs["name"],
      base_url: attrs["base_url"],
      enabled: attrs["enabled"] in [true, "true", nil],
      credential_key: if(present?(token), do: key),
      edge_project: string(attrs["edge_project"])
    }

    with :ok <- known_project(params.edge_project),
         {:ok, addon} <-
           Addon
           |> Ash.Changeset.for_create(:create, params, actor: actor)
           |> Ash.create()
           |> plain(),
         :ok <- store_token(addon, key, token, actor) do
      {:ok, addon}
    end
  end

  # B-14: a typo'd edge project (dashes for underscores) mounted the add-on on a
  # backend that doesn't exist, and every request got a 503.
  defp known_project(nil), do: :ok

  defp known_project(slug) do
    if project_exists?(slug),
      do: :ok,
      else: {:error, "edge project #{inspect(slug)} is not a project here; pick an existing project slug"}
  end

  @doc false
  def project_exists?(slug) when is_binary(slug) do
    OpsCenter.Domain.Project
    |> Ash.Query.filter(slug == ^slug)
    |> Ash.exists?(authorize?: false)
  rescue
    _ -> true
  end

  def project_exists?(_), do: false

  defp store_token(_addon, _key, token, _actor) when token in [nil, ""], do: :ok

  defp store_token(addon, key, token, actor) do
    case Secret.set_secret(@secret_service, key, token, "Bearer for the #{addon.slug} add-on", actor: actor) do
      :ok ->
        :ok

      {:ok, _} ->
        :ok

      {:error, error} ->
        Ash.destroy(addon, authorize?: false)
        plain({:error, error})
    end
  end

  @doc "Enable or disable a registered add-on."
  @spec set_enabled(String.t(), boolean(), map()) :: {:ok, Addon.t()} | {:error, String.t()}
  def set_enabled(id, enabled, actor) do
    with {:ok, addon} <- fetch(id, actor),
         # --- edge path mounts (B-5061) ----------------------------------------------------
         {:ok, addon} <-
           addon
           |> Ash.Changeset.for_update(:update, %{enabled: enabled}, actor: actor)
           |> Ash.update()
           |> plain() do
      sync_edge()
      {:ok, addon}
    end
  end

  @doc "Remove a registered add-on and its stored token."
  @spec delete(String.t(), map()) :: :ok | {:error, String.t()}
  def delete(id, actor) do
    with {:ok, addon} <- fetch(id, actor),
         :ok <- addon |> Ash.destroy(actor: actor) |> plain() do
      if addon.credential_key do
        case Secret.get_by_service_and_key(@secret_service, addon.credential_key,
               actor: actor,
               not_found_error?: false
             ) do
          {:ok, %Secret{} = secret} -> Secret.delete_secret(secret, actor: actor)
          _ -> :ok
        end
      end

      forget(addon.slug)
      sync_edge()
      :ok
    end
  end

  @doc """
  `paths.map` entries for the edge: `{"<core host><mount>/", "be_<project>"}`
  for every enabled, healthy add-on that names its `edge_project` and whose
  manifest mount is a single path segment that no core route uses. The
  trailing `/` makes the edge's prefix match segment-exact (the template
  appends `/` to the request before the lookup). Empty unless
  `:addon_edge_mounts` is on (B-5064 security review).
  """
  @spec edge_entries() :: [{String.t(), String.t()}]
  def edge_entries do
    status = status()

    for entry <- list(),
        {:mounted, mount} <- [mount_status(entry, status)],
        host <- mount_hosts(),
        do: {host <> mount <> "/", "be_" <> entry.edge_project}
  end

  @type mount_reason ::
          :mounts_off
          | :not_healthy
          | :no_edge_project
          | :unknown_project
          | :invalid_path
          | :path_taken
          | :edge_not_ready

  @doc """
  B-13: whether an add-on's mount is live, or why not. With mounts off
  (`:addon_edge_mounts`), nothing is mounted. Otherwise the add-on must be
  healthy, name the project that serves it (`edge_project`, the admin's
  choice), and declare a single-segment `mount_path` that no core route uses.
  """
  @spec mount_status(String.t() | entry()) ::
          {:mounted, String.t()} | {:not_mounted, mount_reason()}
  def mount_status(slug) when is_binary(slug) do
    case Enum.find(all(), &(&1.slug == slug)) do
      nil -> {:not_mounted, :not_healthy}
      entry -> entry |> mount_status(status()) |> with_edge_readiness()
    end
  end

  def mount_status(%{} = entry), do: entry |> mount_status(status()) |> with_edge_readiness()

  # B-14: OpsCenter wants the mount, but an edge can't take paths.map yet (the
  # haproxy role hasn't run with haproxy_addon_mounts). edge_entries/0 doesn't
  # ask this, so the desired map is ready the moment the edge is.
  defp with_edge_readiness({:mounted, _} = mounted) do
    alias OpsCenter.Infrastructure.HAProxyConfigSync

    case HAProxyConfigSync.edge_not_ready(HAProxyConfigSync.paths_map_file()) do
      [] -> mounted
      _ -> {:not_mounted, :edge_not_ready}
    end
  end

  defp with_edge_readiness(other), do: other

  defp mount_status(entry, status) do
    cond do
      not Application.get_env(:ops_center, :addon_edge_mounts, false) ->
        {:not_mounted, :mounts_off}

      not match?(%{status: :healthy}, status[entry.slug]) or not entry.enabled ->
        {:not_mounted, :not_healthy}

      not (is_binary(entry[:edge_project]) and entry[:edge_project] != "") ->
        {:not_mounted, :no_edge_project}

      # B-14: recorded by the last refresh; a status without it (older cache) passes.
      status[entry.slug][:edge_project_known] == false ->
        {:not_mounted, :unknown_project}

      true ->
        mount = status[entry.slug].manifest.mount_path

        cond do
          not single_segment?(mount) -> {:not_mounted, :invalid_path}
          core_segment?(mount) -> {:not_mounted, :path_taken}
          true -> {:mounted, mount}
        end
    end
  end

  defp single_segment?("/" <> segment), do: segment =~ ~r/^[a-z0-9][a-z0-9_-]*$/
  defp single_segment?(_), do: false

  defp core_segment?("/" <> segment), do: segment in core_segments()

  # First path segments core's router serves: a mount there would shadow it.
  defp core_segments do
    OpsCenterWeb.Router
    |> Phoenix.Router.routes()
    |> Enum.map(fn %{path: path} -> path |> String.split("/", trim: true) |> List.first() end)
    |> Enum.reject(&(is_nil(&1) or String.starts_with?(&1, ":")))
    |> Enum.uniq()
  end

  defp mount_hosts do
    hosts =
      Application.get_env(:ops_center, :addon_mount_hosts) ||
        [OpsCenterWeb.Endpoint.config(:url)[:host]]

    hosts |> Enum.filter(&is_binary/1) |> Enum.map(&String.downcase/1) |> Enum.uniq()
  end

  # Reconcile the edge maps now rather than at the next deriver tick (a no-op
  # unless the static edge is on).
  defp sync_edge do
    Task.start(fn -> OpsCenter.Infrastructure.HAProxyConfigSync.sync_domain_maps() end)
    :ok
  end

  defp fetch(id, actor) do
    case Ash.get(Addon, id, actor: actor) do
      {:ok, addon} -> {:ok, addon}
      {:error, _} -> {:error, "no such add-on (or not visible to you)"}
    end
  end

  defp credential_key(slug), do: (slug |> String.upcase() |> String.replace(~r/[^A-Z0-9]/, "_")) <> "_TOKEN"

  defp present?(v), do: is_binary(v) and String.trim(v) != ""

  defp plain({:ok, _} = ok), do: ok
  defp plain(:ok), do: :ok
  defp plain({:error, %{errors: [first | _]}}), do: {:error, describe(first)}
  defp plain({:error, error}), do: {:error, describe(error)}

  defp describe(%{field: field, message: msg}) when not is_nil(field) and is_binary(msg), do: "#{field} #{msg}"

  defp describe(%{message: msg}) when is_binary(msg), do: msg
  defp describe(error) when is_exception(error), do: Exception.message(error)
  defp describe(other), do: inspect(other)

  @doc "Validate a manifest against contract version 1 and the expected slug."
  @spec parse_manifest(map(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse_manifest(%{} = m, slug) do
    with {:ok, version} <- contract(m["contract_version"]),
         :ok <- same_slug(m["slug"], slug),
         {:ok, mount} <- mount_path(m["mount_path"]),
         {:ok, nav} <- nav(m["nav"] || []) do
      {:ok,
       %{
         slug: slug,
         name: string(m["name"]) || slug,
         version: string(m["version"]),
         contract_version: version,
         mount_path: mount,
         capabilities: for(c <- List.wrap(m["capabilities"]), cap = @capabilities[c], do: cap),
         nav: nav
       }}
    end
  end

  def parse_manifest(_, _), do: {:error, "the manifest is not a JSON object"}

  defp contract(v) when v in @contract_versions, do: {:ok, v}

  defp contract(v), do: {:error, "unsupported contract version #{inspect(v)} (supported: #{inspect(@contract_versions)})"}

  defp same_slug(slug, slug), do: :ok

  defp same_slug(other, slug), do: {:error, "the manifest's slug #{inspect(other)} is not #{inspect(slug)}"}

  defp mount_path("/" <> rest = path) when rest != "",
    do: if(String.contains?(path, ["..", "//", " "]), do: bad_mount(path), else: {:ok, String.trim_trailing(path, "/")})

  defp mount_path(path), do: bad_mount(path)

  defp bad_mount(path), do: {:error, "bad mount_path #{inspect(path)}"}

  defp nav(entries) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case nav_entry(entry) do
        {:ok, item} -> {:cont, {:ok, acc ++ [item]}}
        error -> {:halt, error}
      end
    end)
  end

  defp nav(_), do: {:error, "nav must be a list"}

  defp nav_entry(%{"label" => label, "path" => "/" <> _ = path} = e) when is_binary(label) and label != "" do
    case @roles[e["min_role"] || "admin"] do
      nil ->
        {:error, "unknown min_role #{inspect(e["min_role"])}"}

      role ->
        icon = if e["icon"] in @icons, do: e["icon"]
        {:ok, %{label: label, path: path, min_role: role, icon: icon}}
    end
  end

  defp nav_entry(e), do: {:error, "bad nav entry #{inspect(e)}"}

  defp string(v) when is_binary(v) and v != "", do: v
  defp string(_), do: nil

  @doc "Fetch every enabled add-on's manifest and cache the outcome."
  @spec refresh() :: :ok
  def refresh do
    status =
      Map.new(list(), fn entry ->
        {entry.slug, check(entry)}
      end)

    :persistent_term.put(@cache, status)
    :ok
  end

  @doc "Check one add-on now and update its cached status."
  @spec refresh(String.t()) :: :ok
  def refresh(slug) do
    case entry(slug) do
      nil -> forget(slug)
      entry -> :persistent_term.put(@cache, Map.put(status(), slug, check(entry)))
    end

    :ok
  end

  @doc "Cached health per slug."
  @spec status() :: %{String.t() => map()}
  def status, do: :persistent_term.get(@cache, %{})

  @doc false
  def reset_cache, do: :persistent_term.erase(@cache)

  defp forget(slug) do
    :persistent_term.put(@cache, Map.delete(status(), slug))
    :ok
  end

  defp check(entry) do
    now = DateTime.utc_now()

    result =
      case Req.get(entry.base_url <> "/api/addon/manifest", request_opts(entry)) do
        {:ok, %Req.Response{status: 200, body: body}} ->
          parse_manifest(body, entry.slug)

        {:ok, %Req.Response{status: status}} ->
          {:error, "the manifest request returned HTTP #{status}"}

        {:error, error} ->
          {:error, "cannot reach the add-on: #{describe(error)}"}
      end

    case result do
      {:ok, manifest} ->
        %{
          status: :healthy,
          manifest: manifest,
          version: manifest.version,
          error: nil,
          checked_at: now,
          edge_project_known: is_nil(entry[:edge_project]) or project_exists?(entry[:edge_project])
        }

      {:error, reason} ->
        Logger.warning("add-on #{entry.slug}: #{reason}")
        %{status: :unhealthy, manifest: nil, version: nil, error: reason, checked_at: now}
    end
  end

  defp request_opts(entry) do
    headers = if entry.token, do: [{"authorization", "Bearer " <> entry.token}], else: []

    Keyword.merge(
      [headers: headers, receive_timeout: @timeout_ms, retry: false],
      Application.get_env(:ops_center, :addon_http_opts, [])
    )
  end

  @doc """
  Sidebar sections for `user`: one per enabled, healthy add-on with the `ui`
  capability, holding the entries the user's role may see. Links are
  `mount_path <> path`.
  """
  @spec nav_for(map() | nil) :: [map()]
  def nav_for(nil), do: []

  def nav_for(user) do
    rank = @rank[Map.get(user, :platform_role)] || 0
    cache = status()

    for entry <- list(),
        %{status: :healthy, manifest: m} <- [cache[entry.slug]],
        :ui in m.capabilities,
        routable?(entry, cache),
        items = for(i <- m.nav, rank >= @rank[i.min_role], do: item(m, i)),
        items != [] do
      %{slug: entry.slug, name: m.name, items: items}
    end
  end

  # B-13: with mounts on, links only for a live mount (a dead mount's links
  # land on core: Not Found). With mounts off, the operator routes the
  # add-on's path some other way, so the links stay.
  defp routable?(entry, cache) do
    case entry |> mount_status(cache) |> with_edge_readiness() do
      {:mounted, _} -> true
      {:not_mounted, :mounts_off} -> true
      _ -> false
    end
  end

  defp item(m, i) do
    href = if i.path == "/", do: m.mount_path, else: m.mount_path <> i.path
    %{label: i.label, href: href, icon: i.icon}
  end
end

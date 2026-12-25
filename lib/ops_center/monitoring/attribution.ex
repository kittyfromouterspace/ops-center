defmodule OpsCenter.Monitoring.Attribution do
  @moduledoc """
  Which project a finding is about, and which projects feel it.

  Every alert gets:

    * an **owner** (`Alert.project_id`) — the one project whose thing is broken,
      or `nil` for a host/platform finding;
    * **affected projects** (`AlertAffectedProject` rows) — everyone whose
      members should see it. The owner is always among them; a host finding with
      no owner affects every project with a replica on that host.

  Before this, the project lived only inside the free-form `scope_key`, in eight
  shapes, and `Alert.project_id` was never written — so the membership read
  policy matched nothing and every delivery channel guessed the project from
  `service_name`.

  ## Where the project comes from (first hit wins)

  1. `Finding.project` — the explicit field; new rules should set it.
  2. Legacy metadata keys rules already write: `"project_slug"`, `"project"`,
     `"slug"`, `"project_id"`.
  3. A database name (`"database"` / `"database_name"`) owned by exactly one
     project.
  4. The scope itself, when it IS a slug or starts with `slug/`.

  Every candidate is checked against the real project list, so a metadata key
  that happens to hold something else (a placement, a server) never invents an
  owner. `resolve/3` is pure; `load_context/0` does the reads once per dispatch.
  """

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  require Logger

  @type context :: %{
          slug_to_id: %{String.t() => String.t()},
          id_to_slug: %{String.t() => String.t()},
          ids: MapSet.t(String.t()),
          db_to_slugs: %{String.t() => [String.t()]},
          server_to_ids: %{String.t() => [String.t()]},
          ip_to_server: %{String.t() => String.t()},
          id_to_environment: %{String.t() => :test | :live},
          loaded: boolean()
        }

  @type result :: %{
          project_id: String.t() | nil,
          affected: %{String.t() => :owner | :shared | :host},
          host: String.t() | nil
        }

  @slug_keys ["project_slug", "project", "slug"]
  @db_keys ["database", "database_name"]
  @multi_keys ["projects", "projects_affected"]

  @doc "An empty context: nothing resolves. Used when the reads fail."
  @spec empty_context() :: context()
  def empty_context,
    do: %{
      slug_to_id: %{},
      id_to_slug: %{},
      ids: MapSet.new(),
      db_to_slugs: %{},
      server_to_ids: %{},
      ip_to_server: %{},
      id_to_environment: %{},
      loaded: false
    }

  @doc """
  Load the lookup tables once. Never raises: a failed read yields an empty
  context, so attribution degrades to "unattributed" (admin-only) rather than
  stopping alerts from being written.
  """
  @spec load_context() :: context()
  def load_context do
    projects = read!(Project, load: [:database])
    servers = read!(Server)
    replicas = read!(ReplicaState)

    server_name = Map.new(servers, &{&1.id, &1.name})

    %{
      slug_to_id: names_to_ids(projects),
      id_to_slug: Map.new(projects, &{&1.id, &1.slug}),
      ids: MapSet.new(projects, & &1.id),
      db_to_slugs: db_to_slugs(projects),
      server_to_ids:
        replicas
        |> Enum.filter(&Map.has_key?(server_name, &1.server_id))
        |> Enum.group_by(&Map.fetch!(server_name, &1.server_id), & &1.project_id)
        |> Map.new(fn {server, ids} -> {server, Enum.uniq(ids)} end),
      # B-3229: log idents name a process, not a project. A replica's observed
      # IP (or a BEAM node's `host@ip`) is the bridge back to its server.
      ip_to_server:
        replicas
        |> Enum.filter(fn r ->
          Map.has_key?(server_name, r.server_id) and is_binary(r.observed_ip)
        end)
        |> Map.new(&{&1.observed_ip, Map.fetch!(server_name, &1.server_id)}),
      # B-64: the alert policy caps a test project's paging route.
      id_to_environment:
        for(
          %{environment: env} = p <- projects,
          env in [:test, :live],
          into: %{},
          do: {p.id, env}
        ),
      loaded: true
    }
  rescue
    e ->
      Logger.warning("Monitoring.Attribution: context load failed, alerts go unattributed: #{Exception.message(e)}")

      empty_context()
  end

  @doc """
  Every name a project goes by → its id. The slug always; plus its release name
  and the OTP app name behind `release_module` (`BlogApp.Release` → `blog_app`),
  because logs name the app, not the slug — the blog's log findings arrive as
  `blog_app`. An alias never shadows another project's slug, and an alias two
  projects share is dropped rather than guessed.
  """
  @spec names_to_ids([map()]) :: %{String.t() => String.t()}
  def names_to_ids(projects) do
    slugs = Map.new(projects, &{&1.slug, &1.id})

    aliases =
      projects
      |> Enum.flat_map(fn p -> Enum.map(aliases(p), &{&1, p.id}) end)
      |> Enum.reject(fn {name, _} -> Map.has_key?(slugs, name) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.flat_map(fn
        {name, [id]} -> [{name, id}]
        {name, ids} -> if ids |> Enum.uniq() |> length() == 1, do: [{name, hd(ids)}], else: []
      end)
      |> Map.new()

    Map.merge(aliases, slugs)
  end

  defp aliases(p) do
    app =
      case Map.get(p, :release_module) do
        mod when is_binary(mod) and mod != "" ->
          mod |> String.split(".") |> hd() |> Macro.underscore()

        _ ->
          nil
      end

    Enum.filter([Map.get(p, :release_name), app], &(is_binary(&1) and &1 != ""))
  end

  @doc """
  The owner project id for a bare name (a log scope, a service name), or nil.
  Loads the project list only — for callers outside a dispatch.
  """
  @spec project_id_for_name(String.t() | nil) :: String.t() | nil
  def project_id_for_name(name) when is_binary(name) do
    names = names_to_ids(read!(Project))
    ctx = %{empty_context() | slug_to_id: names, loaded: true}
    slug = scope_slug(name, ctx)
    slug && names[slug]
  rescue
    _ -> nil
  end

  def project_id_for_name(_), do: nil

  @doc false
  # A project names its database by the `database_name` column; the `database`
  # relationship is set for some projects only. Blank and "none" mean no DB.
  def db_to_slugs(projects) do
    projects
    |> Enum.flat_map(fn p ->
      [Map.get(p, :database_name), database_relation_name(p)]
      |> Enum.filter(&(is_binary(&1) and &1 not in ["", "none"]))
      |> Enum.uniq()
      |> Enum.map(&{&1, p.slug})
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp database_relation_name(%{database: %{name: name}}), do: name
  defp database_relation_name(_), do: nil

  defp read!(resource, opts \\ []) do
    {:ok, rows} = Ash.read(resource, Keyword.merge([authorize?: false, page: false], opts))
    rows
  end

  @doc """
  B-3229: turn a raw log scope (a process/app name) into a stable key that
  names its project or host. `hints` are the finding's metadata and log entries;
  a VM IP or a BEAM `name@ip` resolves through ReplicaState to a server.

  The raw ident is kept as the last segment so the key stays searchable and
  dedupe-stable, and no guess is made when a host runs several projects.
  """
  @spec resolve_log_scope(String.t() | nil, [map() | nil]) :: map()
  def resolve_log_scope(ident, hints \\ []) do
    ctx = load_context()
    ident = if is_binary(ident) and ident != "", do: ident, else: "unknown"
    host = host_from_hints(List.wrap(hints), ctx)

    project_id =
      cond do
        id = ctx.slug_to_id[ident] ->
          id

        id = ctx.slug_to_id[hd(String.split(ident, "/", parts: 2))] ->
          id

        host != nil and length(Map.get(ctx.server_to_ids, host, [])) == 1 ->
          hd(Map.fetch!(ctx.server_to_ids, host))

        true ->
          nil
      end

    prefix =
      cond do
        project_id -> Map.get(ctx.id_to_slug, project_id)
        host -> "host:#{host}"
        true -> nil
      end

    %{
      scope_key: if(prefix, do: "#{prefix}/#{ident}", else: ident),
      project_id: project_id,
      host: host,
      ident: ident
    }
  rescue
    _ -> %{scope_key: ident || "unknown", project_id: nil, host: nil, ident: ident || "unknown"}
  end

  defp host_from_hints(hints, ctx) do
    Enum.find_value(hints, fn
      nil ->
        nil

      hint when is_map(hint) ->
        Enum.find_value(~w(host server server_name hostname node), fn key ->
          case Map.get(hint, key) do
            value when is_binary(value) -> server_for(value, ctx)
            _ -> nil
          end
        end)

      _ ->
        nil
    end)
  end

  defp server_for(value, ctx) do
    cond do
      Regex.match?(~r/^server\d+$/, value) ->
        value

      String.contains?(value, "@") ->
        [_, ip] = String.split(value, "@", parts: 2)
        Map.get(ctx.ip_to_server, ip)

      Regex.match?(~r/^\d{1,3}(?:\.\d{1,3}){3}$/, value) ->
        Map.get(ctx.ip_to_server, value)

      true ->
        nil
    end
  end

  @doc """
  Attribute a finding (pure). `service_name` is the alert's identity string —
  the scope, or the rule's short name for an unscoped finding.
  """
  @spec resolve(Finding.t(), String.t() | nil, context()) :: result()
  def resolve(%Finding{} = f, service_name, ctx) do
    meta = f.metadata || %{}
    db_slugs = db_slugs(meta, ctx)

    owner_slug =
      first_known_slug([f.project | Enum.map(@slug_keys, &meta[&1])], ctx) ||
        single(db_slugs) ||
        scope_slug(service_name, ctx)

    owner_id = (owner_slug && ctx.slug_to_id[owner_slug]) || known_id(meta["project_id"], ctx)

    host =
      f.server || string(meta["server"]) || string(meta["server_name"]) ||
        host_from_scope(service_name)

    explicit =
      [f.affected_projects | Enum.map(@multi_keys, &meta[&1])]
      |> Enum.flat_map(&List.wrap/1)
      |> Kernel.++(db_slugs)
      # Only names: `projects_affected` is a COUNT on some rules.
      |> Enum.filter(&(is_binary(&1) or (is_atom(&1) and not is_nil(&1))))
      |> Enum.flat_map(&List.wrap(ctx.slug_to_id[to_string(&1)]))

    # A host finding with no owner is felt by everything on that host. One WITH
    # an owner (a VM's disk on a compute host) is that project's alone — fanning it out
    # to every neighbour would be exactly the noise this exists to remove.
    via_host = if is_nil(owner_id) and host, do: Map.get(ctx.server_to_ids, host, []), else: []

    # Later entries never overwrite earlier ones: owner beats shared beats host.
    affected =
      [{owner_id, :owner}]
      |> Enum.concat(Enum.map(explicit, &{&1, :shared}))
      |> Enum.concat(Enum.map(via_host, &{&1, :host}))
      |> Enum.reject(fn {id, _} -> is_nil(id) end)
      |> Enum.reduce(%{}, fn {id, via}, acc -> Map.put_new(acc, id, via) end)

    %{project_id: owner_id, affected: affected, host: host}
  end

  defp first_known_slug(candidates, ctx) do
    Enum.find_value(candidates, fn
      s when is_binary(s) -> if Map.has_key?(ctx.slug_to_id, s), do: s
      a when is_atom(a) and not is_nil(a) -> first_known_slug([Atom.to_string(a)], ctx)
      _ -> nil
    end)
  end

  defp db_slugs(meta, ctx) do
    Enum.find_value(@db_keys, [], fn k ->
      case meta[k] do
        name when is_binary(name) -> Map.get(ctx.db_to_slugs, name)
        _ -> nil
      end
    end)
  end

  defp single([one]), do: one
  defp single(_), do: nil

  defp scope_slug(name, ctx) when is_binary(name) do
    first = name |> String.split("/", parts: 2) |> hd()
    first_known_slug([name, first], ctx)
  end

  defp scope_slug(_, _), do: nil

  defp known_id(id, ctx) when is_binary(id), do: if(MapSet.member?(ctx.ids, id), do: id)
  defp known_id(_, _), do: nil

  defp string(s) when is_binary(s) and s != "", do: s
  defp string(_), do: nil

  # Same shape `Monitoring.alert_host/1` recognises: a `serverN` segment.
  defp host_from_scope(name) when is_binary(name) do
    name |> String.split(["/", ":"]) |> Enum.find(&Regex.match?(~r/^server\d+$/, &1))
  end

  defp host_from_scope(_), do: nil
end

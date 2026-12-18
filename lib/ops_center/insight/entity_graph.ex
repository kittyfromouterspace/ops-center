defmodule OpsCenter.Insight.EntityGraph do
  @moduledoc """
  B-2480 / B-2494: the typed dependency map the correlator walks.

  Nodes are entity refs (`project:<slug>`, `server:<name>`, `database:<name>`,
  `managed_service:<name>`, `domain:<host>`, `package:<name>@<version>`,
  `advisory:<id>`). Edges, each kept in both directions:

  | edge | from | source |
  |---|---|---|
  | `runs_on` / `hosts` | project ↔ server | `ReplicaState` |
  | `uses` / `used_by` | project ↔ database | `Project.database_name` |
  | `primary_on` / `primary_of` | database ↔ server | `Database.primary_server_id` |
  | `service_on` / `runs_service` | managed service ↔ server | `ManagedService.hosts` (enabled), with `criticality` |
  | `serves` / `served_by` | project ↔ domain | `Project.domain` + `domains`; such a project is `user_facing` |
  | `depends_on` / `depended_on_by` | project ↔ package | the latest `DependencySnapshot` lock, only packages with a live advisory |
  | `affected_by` / `affects` | package ↔ advisory | `DepPackageAdvisory` (not withdrawn) |

  B-2500: the graph also carries `server_of_ip`, the data-driven
  `IP → server name` map the correlator resolves log hosts with — every
  replica's `ReplicaState.observed_ip` plus each project's overlay/cluster
  address from `Topology.project_cluster_ip/4` — so an address outside the
  fc-bridge numbering convention (`172.20.N.x`) still names its server.

  `neighbours/2` is the one notion of "one hop": `Queries.neighbourhood/2`,
  `HostFanout` and `ChangeProximity` (via `projects_on/2`) and `DbShared` all
  read through it.

  `build/1` is pure, so a rule's fixture can hand it rows. It still accepts the
  v1 list of `{project, server}` pairs. `load/0` rebuilds the graph on every
  correlation run (once a minute, in its own job); it is a handful of small
  reads, far cheaper than caching it correctly.
  """

  alias OpsCenter.Domain.Database
  alias OpsCenter.Domain.DepPackageAdvisory
  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Repo

  require Ash.Query

  @type edges :: %{String.t() => MapSet.t(String.t())}
  @type t :: %{
          runs_on: edges(),
          hosts: edges(),
          uses: edges(),
          used_by: edges(),
          primary_on: edges(),
          primary_of: edges(),
          service_on: edges(),
          runs_service: edges(),
          serves: edges(),
          served_by: edges(),
          depends_on: edges(),
          depended_on_by: edges(),
          affected_by: edges(),
          affects: edges(),
          criticality: %{String.t() => String.t()},
          user_facing: MapSet.t(String.t()),
          # B-2500: data-driven IP → server name (ReplicaState rows + the
          # per-project cluster IPs). The correlator's host resolution reads
          # this; `Topology` is only the fallback.
          server_of_ip: %{String.t() => String.t()}
        }

  @edge_keys ~w(runs_on hosts uses used_by primary_on primary_of service_on runs_service
                serves served_by depends_on depended_on_by affected_by affects)a

  # entity type → [{edge key, edge label, neighbour type}]
  @hops %{
    "project" => [
      {:runs_on, "runs_on", "server"},
      {:uses, "uses", "database"},
      {:serves, "serves", "domain"},
      {:depends_on, "depends_on", "package"}
    ],
    "server" => [
      {:hosts, "hosts", "project"},
      {:primary_of, "primary_of", "database"},
      {:runs_service, "runs_service", "managed_service"}
    ],
    "database" => [{:used_by, "used_by", "project"}, {:primary_on, "primary_on", "server"}],
    "managed_service" => [{:service_on, "runs_on", "server"}],
    "domain" => [{:served_by, "served_by", "project"}],
    "package" => [
      {:affected_by, "affected_by", "advisory"},
      {:depended_on_by, "depended_on_by", "project"}
    ],
    "advisory" => [{:affects, "affects", "package"}]
  }

  @doc "An empty graph: every rule degrades to 'no topology edges'."
  @spec empty() :: t()
  def empty do
    @edge_keys
    |> Map.new(&{&1, %{}})
    |> Map.merge(%{criticality: %{}, user_facing: MapSet.new(), server_of_ip: %{}})
  end

  @doc """
  Build from plain rows (pure). `inputs` keys, all optional:

    * `replicas` — `[{project_slug, server_name}]`
    * `projects` — `[%{slug, database_name, domain, domains}]`
    * `databases` — `[%{name, primary_server}]`
    * `services` — `[%{name, hosts, criticality, enabled}]`
    * `advisories` — `[%{package, version, ghsa_id}]`
    * `locks` — `[{project_slug, %{package => version}}]`
    * `server_of_ip` — `%{ip => server_name}` (B-2500): the address map the
      correlator resolves log hosts through

  A bare list is the v1 form: `{project, server}` pairs.
  """
  @spec build(map() | [{String.t(), String.t()}]) :: t()
  def build(pairs) when is_list(pairs), do: build(%{replicas: pairs})

  def build(inputs) when is_map(inputs) do
    replicas =
      inputs |> Map.get(:replicas, []) |> Enum.reject(fn {p, s} -> blank?(p) or blank?(s) end)

    projects = Map.get(inputs, :projects, [])

    uses = for p <- projects, not blank?(p[:database_name]), do: {p.slug, p.database_name}

    primaries =
      for d <- Map.get(inputs, :databases, []),
          not blank?(d[:name]),
          not blank?(d[:primary_server]),
          do: {d.name, d.primary_server}

    services =
      Enum.filter(Map.get(inputs, :services, []), &(Map.get(&1, :enabled, true) != false))

    service_hosts = for s <- services, h <- List.wrap(s[:hosts]), not blank?(h), do: {s.name, h}

    serves =
      for p <- projects,
          d <- Enum.uniq([p[:domain] | List.wrap(p[:domains])]),
          not blank?(d),
          do: {p.slug, d}

    advisories =
      for a <- Map.get(inputs, :advisories, []),
          not blank?(a[:ghsa_id]),
          do: {pkg(a.package, a.version), a.ghsa_id}

    advised = MapSet.new(advisories, &elem(&1, 0))

    depends =
      for {slug, lock} <- Map.get(inputs, :locks, []),
          is_map(lock),
          {name, version} <- lock,
          is_binary(version),
          MapSet.member?(advised, pkg(name, version)),
          do: {slug, pkg(name, version)}

    %{
      runs_on: group(replicas),
      hosts: group(replicas, :reverse),
      uses: group(uses),
      used_by: group(uses, :reverse),
      primary_on: group(primaries),
      primary_of: group(primaries, :reverse),
      service_on: group(service_hosts),
      runs_service: group(service_hosts, :reverse),
      serves: group(serves),
      served_by: group(serves, :reverse),
      depends_on: group(depends),
      depended_on_by: group(depends, :reverse),
      affected_by: group(advisories),
      affects: group(advisories, :reverse),
      criticality: Map.new(services, &{&1.name, to_string(&1[:criticality] || "normal")}),
      user_facing: MapSet.new(serves, &elem(&1, 0)),
      server_of_ip:
        inputs
        |> Map.get(:server_of_ip, %{})
        |> Enum.reject(fn {ip, server} -> blank?(ip) or blank?(server) end)
        |> Map.new(fn {ip, server} -> {to_string(ip), to_string(server)} end)
    }
  end

  @doc "Load from the database. `empty/0` on any failure — never raises."
  @spec load() :: t()
  def load do
    with {:ok, replicas} <- Ash.read(ReplicaState, authorize?: false),
         {:ok, projects} <- Ash.read(Project, authorize?: false),
         {:ok, servers} <- Ash.read(Server, authorize?: false) do
      slug = Map.new(projects, &{&1.id, &1.slug})
      name = Map.new(servers, &{&1.id, &1.name})
      network_id = Map.new(projects, &{&1.id, &1.network_id})

      build(%{
        replicas: Enum.map(replicas, &{slug[&1.project_id], name[&1.server_id]}),
        server_of_ip: server_of_ip(replicas, name, network_id),
        projects:
          Enum.map(
            projects,
            &%{
              slug: &1.slug,
              database_name: &1.database_name,
              domain: &1.domain,
              domains: &1.domains
            }
          ),
        databases: read_or_empty(Database, &%{name: &1.name, primary_server: name[&1.primary_server_id]}),
        services:
          read_or_empty(
            ManagedService,
            &%{name: &1.name, hosts: &1.hosts, criticality: &1.criticality, enabled: &1.enabled}
          ),
        advisories:
          DepPackageAdvisory
          |> Ash.Query.filter(is_nil(withdrawn_at))
          |> read_or_empty(&%{package: &1.package_name, version: &1.version, ghsa_id: &1.ghsa_id}),
        locks: latest_locks(slug)
      })
    else
      _ -> empty()
    end
  rescue
    _ -> empty()
  end

  # B-2500: the addresses a log line may arrive under, per replica row:
  #
  #   * `observed_ip` — the VM's fc-bridge address, kernel truth from the
  #     Fusebox pump (no topology rule, so it holds for a future server10+
  #     or any deviation);
  #   * the project's overlay / cluster address from
  #     `Topology.project_cluster_ip/4` — what a node's BEAM name and its
  #     log lines carry (`<node>@10.10.<network_id>.x`, e.g. the ops_center
  #     VM's cluster address). The artifact hash is `observed_version`, the
  #     artifact the VM reports RUNNING, which is the one its eth1 was
  #     derived from.
  defp server_of_ip(replicas, name, network_id) do
    replicas
    |> Enum.flat_map(fn r ->
      server = name[r.server_id]

      ips = [
        r.observed_ip,
        OpsCenter.Topology.project_cluster_ip(
          network_id[r.project_id],
          server,
          r.observed_version,
          r.placement_name || "default"
        )
      ]

      for ip <- ips, is_binary(ip), ip != "", is_binary(server), do: {ip, server}
    end)
    |> Map.new()
  end

  @doc """
  One typed hop from `entity` (a ref like `"project:blog"`): a list of
  `{edge_label, neighbour_ref}`, sorted. Unknown types have no neighbours.
  """
  @spec neighbours(t(), String.t()) :: [{String.t(), String.t()}]
  def neighbours(graph, entity) when is_binary(entity) do
    case String.split(entity, ":", parts: 2) do
      [type, id] ->
        @hops
        |> Map.get(type, [])
        |> Enum.flat_map(fn {key, label, to_type} ->
          graph
          |> Map.get(key, %{})
          |> Map.get(id, MapSet.new())
          |> Enum.map(&{label, "#{to_type}:#{&1}"})
        end)
        |> Enum.sort()

      _ ->
        []
    end
  end

  @doc "Projects with a replica on `server` (the `hosts` hop)."
  @spec projects_on(t(), String.t()) :: MapSet.t(String.t())
  def projects_on(graph, server) do
    for {"hosts", "project:" <> p} <- neighbours(graph, "server:#{server}"),
        into: MapSet.new(),
        do: p
  end

  @doc "Projects that use `database` (the `used_by` hop)."
  @spec projects_using(t(), String.t()) :: MapSet.t(String.t())
  def projects_using(graph, database) do
    for {"used_by", "project:" <> p} <- neighbours(graph, "database:#{database}"),
        into: MapSet.new(),
        do: p
  end

  @doc "Whether `project` serves a public domain."
  @spec user_facing?(t(), String.t()) :: boolean()
  def user_facing?(graph, project), do: MapSet.member?(graph.user_facing, project)

  # Only the newest snapshot per project, and only the lock columns: the table
  # keeps every build's manifest.
  defp latest_locks(slug) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT DISTINCT ON (project_id) project_id, elixir_lock, js_lock
        FROM dependency_snapshots
        ORDER BY project_id, inserted_at DESC
        """,
        [],
        timeout: 15_000
      )

    for [project_id, elixir, js] <- rows,
        project = slug[Ecto.UUID.cast!(project_id)],
        project != nil,
        lock = Map.merge(js || %{}, elixir || %{}),
        do: {project, lock}
  rescue
    _ -> []
  end

  defp read_or_empty(query, fun) do
    case Ash.read(query, authorize?: false) do
      {:ok, rows} -> Enum.map(rows, fun)
      _ -> []
    end
  rescue
    _ -> []
  end

  defp pkg(name, version), do: "#{name}@#{version}"

  defp blank?(v), do: v in [nil, ""]

  defp group(pairs, dir \\ :forward) do
    Enum.reduce(pairs, %{}, fn {a, b}, acc ->
      {k, v} = if dir == :forward, do: {a, b}, else: {b, a}
      Map.update(acc, k, MapSet.new([v]), &MapSet.put(&1, v))
    end)
  end
end

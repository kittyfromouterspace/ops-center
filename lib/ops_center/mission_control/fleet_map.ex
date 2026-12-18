defmodule OpsCenter.MissionControl.FleetMap do
  @moduledoc """
  B-2495 phase (c): the fleet map. One card per host:

    * what runs there, from `EntityGraph` v2 (B-2494): the projects with a
      replica on it, the databases whose primary it is, the managed services it
      runs (with criticality);
    * how it is doing: disk / memory / swap / load / CPU, the newest row of each
      from `MetricHelpers.recent_query/1` (last 15 min), and the worst
      replica memory PSI on it (`ReplicaState.psi_mem_some_avg10`, the
      `VmMemoryPressure` signal; there is no host-level PSI feed);
    * its colour: the worst band of the open situations touching it.

  A situation colours a HOST when it is about the host, not merely about
  something running there:

    * it names `server:<host>`, or a database whose primary is there; or
    * it names NO server, involves a project with a replica there, AND at
      least one member is in a host-relevant category (availability / capacity / database / platform /
      deploy / application: the ChangeProximity anomaly set plus platform).

  Never: a `same_advisory` situation, or one whose members are all
  `dependencies` (coding-agent review of #322: the day's dependency CVEs painted
  every example_app host P2, so worst-host ordering just sorted advisories).

  Each project CHIP keeps the full band, CVEs included, so the card still shows
  which tenant has open work.

  `assemble/1` is pure (the inputs are plain rows); `Board.load/2` reads them.
  A metric older than the window simply reads nil: a silent host is
  `HostSilent`'s job to explain, not the map's to guess.
  """

  alias OpsCenter.Insight.EntityGraph

  @band_rank %{"P1" => 1, "P2" => 2, "P3" => 3, "P4" => 4}
  @metric_types ~w(disk memory swap cpu)a
  @host_categories ~w(availability capacity database platform deploy application)
  @category_by_type Map.new(OpsCenter.Monitoring.Category.table(), fn {t, c} ->
                      {to_string(t), to_string(c)}
                    end)

  @doc """
  Build the map (pure). `raw` keys: `graph` (EntityGraph), `servers`
  (`[%{name}]`), `situations` (open situation rows with `band`, `projects`,
  `entities`, `root_entities`), `metrics` (recent Metric rows with `server`,
  `metric_type`, `value`, `recorded_at`, `labels`) and `replicas`
  (`[%{project, server, psi}]`).
  """
  @spec assemble(map()) :: [map()]
  def assemble(raw) do
    graph = raw.graph
    situations = Map.get(raw, :situations, [])
    metrics = latest_metrics(Map.get(raw, :metrics, []))
    psi = worst_psi(Map.get(raw, :replicas, []))

    names =
      raw
      |> Map.get(:servers, [])
      |> Enum.map(& &1.name)
      |> Kernel.++(Map.keys(graph.hosts))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    names
    |> Enum.map(&host(&1, graph, situations, metrics, psi))
    |> Enum.sort_by(&{rank(&1.band), &1.name})
  end

  defp host(name, graph, situations, metrics, psi) do
    hops = EntityGraph.neighbours(graph, "server:#{name}")
    projects = for {"hosts", "project:" <> p} <- hops, do: p
    databases = for {"primary_of", "database:" <> d} <- hops, do: d
    services = for {"runs_service", "managed_service:" <> s} <- hops, do: s

    touching = Enum.filter(situations, &touches?(&1, name, projects, databases))

    %{
      name: name,
      band: worst(touching),
      situation_count: length(touching),
      projects:
        projects
        |> Enum.map(fn p ->
          %{
            slug: p,
            band: situations |> Enum.filter(&(p in (&1.projects || []))) |> worst(),
            user_facing: EntityGraph.user_facing?(graph, p)
          }
        end)
        |> Enum.sort_by(&{rank(&1.band), &1.slug}),
      databases: Enum.sort(databases),
      services:
        services
        |> Enum.sort()
        |> Enum.map(&%{name: &1, criticality: Map.get(graph.criticality, &1, "normal")}),
      metrics: Map.get(metrics, name, %{}),
      psi: Map.get(psi, name)
    }
  end

  defp touches?(s, host, projects, databases) do
    entities = (s.entities || []) ++ (s.root_entities || [])
    categories = categories(s)

    cond do
      excluded?(s, categories) ->
        false

      "server:#{host}" in entities ->
        true

      Enum.any?(databases, &("database:#{&1}" in entities)) ->
        true

      # A situation that names a server is about THAT server. A host alert
      # also lists the host's projects as affected (host_storage_pressure on
      # a compute host, 2026-11-07), and without this every host running those
      # projects lit up with a compute host's disk.
      Enum.any?(entities, &String.starts_with?(&1, "server:")) ->
        false

      Enum.any?(s.projects || [], &(&1 in projects)) ->
        Enum.any?(categories, &(&1 in @host_categories))

      true ->
        false
    end
  end

  defp excluded?(s, categories) do
    "same_advisory" in [Map.get(s, :rule) | List.wrap(Map.get(s, :rules))] or
      (categories != [] and Enum.all?(categories, &(&1 == "dependencies")))
  end

  # The members' categories: each alert member's `alert_type:<t>` entity read
  # through the category table (by string, so no atoms are made), and
  # `application` for a log-finding member.
  defp categories(s) do
    from_alerts =
      for "alert_type:" <> t <- Map.get(s, :entities) || [],
          do: Map.get(@category_by_type, t, "platform")

    from_logs =
      if Enum.any?(Map.get(s, :members) || [], &String.starts_with?(&1, "log_findings:")),
        do: ["application"],
        else: []

    Enum.uniq(from_alerts ++ from_logs)
  end

  # Newest row per (server, type); load reads its 1-minute window.
  defp latest_metrics(rows) do
    rows
    |> Enum.filter(&(is_binary(&1.server) and metric_key(&1) != nil))
    |> Enum.group_by(&{&1.server, metric_key(&1)})
    |> Enum.reduce(%{}, fn {{server, key}, rs}, acc ->
      newest = Enum.max_by(rs, & &1.recorded_at, DateTime)

      Map.update(acc, server, %{key => newest.value, :at => newest.recorded_at}, fn m ->
        m
        |> Map.put(key, newest.value)
        |> Map.update(:at, newest.recorded_at, &Enum.max([&1, newest.recorded_at], DateTime))
      end)
    end)
  end

  defp metric_key(%{metric_type: t}) when t in @metric_types, do: t

  defp metric_key(%{metric_type: :load, labels: labels}) when is_map(labels) do
    if labels["window"] == "1", do: :load1
  end

  defp metric_key(_), do: nil

  defp worst_psi(replicas) do
    replicas
    |> Enum.filter(&(is_binary(&1.server) and is_number(&1.psi)))
    |> Enum.group_by(& &1.server)
    |> Map.new(fn {server, rs} ->
      top = Enum.max_by(rs, & &1.psi)
      {server, %{value: top.psi, project: top.project}}
    end)
  end

  defp worst([]), do: nil
  defp worst(situations), do: situations |> Enum.map(& &1.band) |> Enum.min_by(&rank/1)

  defp rank(band), do: Map.get(@band_rank, band, 5)
end

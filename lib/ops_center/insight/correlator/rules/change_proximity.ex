defmodule OpsCenter.Insight.Correlator.Rules.ChangeProximity do
  @moduledoc """
  B-2479/B-2480 rule `change_proximity`: "what changed just before".

  A `:change` signal (a deploy, a build, a config / secret / binding write) on
  entity X, followed within 30 minutes by an anomaly on X or on a graph
  neighbour of X, is evidence the change caused it. Anomaly = an alert whose
  category says something is wrong in operation (availability, application,
  deploy, capacity, database) — not a dependency advisory or a pending update.

  Linked `via: "direct"` only on IDENTITY: the change was on a project the
  alert is owned by / scoped to (`owner_slug`, or the alert's own
  `project_slug`). Everything else is topology, `via: "neighbour"` (B-2486):
  a `project:` ref that reached the alert through the host fan-out is not the
  alert's identity, and neither is a shared `server:` the change merely
  happened on. Edges point change → alert and carry the lag in seconds; each
  alert keeps its 3 nearest preceding changes.

  B-2486: one artifact's signals collapse before linking. A build `:ready`,
  its swap start and its swap end (and a build retry) land within ~90 s; group
  them by (project, artifact / target version) within 10 minutes and keep the
  EARLIEST as the root, so the situation key (`change_proximity:change:<id>`)
  is stable as the later signals arrive. Writes without a version (config /
  secret / binding events) never collapse.

  The change itself is not a situation member: two alerts after the same change
  are grouped THROUGH it, and the change is the situation's root candidate.
  """

  alias OpsCenter.Insight.EntityGraph

  @window_s 30 * 60
  @per_alert 3
  @anomaly_categories ~w(availability application deploy capacity database)
  # A retry / swap pair sits well inside this; a re-deploy an hour later is a
  # change of its own.
  @collapse_window_s 10 * 60

  @spec edges([map()], map(), [map()]) :: [map()]
  def edges(_observations, _graph, []), do: []

  def edges(observations, graph, changes) do
    roots = collapse(changes)

    Enum.flat_map(observations, fn alert ->
      if alert.category in @anomaly_categories and match?(%DateTime{}, alert.first_failed_at) do
        roots
        |> Enum.flat_map(&edge(&1, alert, graph))
        |> Enum.sort_by(& &1.numbers["lag_s"])
        |> Enum.take(@per_alert)
      else
        []
      end
    end)
  end

  defp edge(change, alert, graph) do
    lag = DateTime.diff(alert.first_failed_at, change.observed_at, :second)

    with true <- lag >= 0 and lag <= @window_s,
         {via, entity} <- link(change.entities, alert.entities, graph, owned_refs(alert)) do
      [
        %{
          rule: "change_proximity",
          from: "signals:#{change.id}",
          to: alert.id,
          numbers: %{
            "lag_s" => lag,
            "entity" => entity,
            "via" => via,
            "change" => (change.facts || %{})["change"]
          }
        }
      ]
    else
      _ -> []
    end
  end

  # The alert's OWN projects as `project:` refs. A shared ref on them is
  # identity; every other project ref the alert carries arrived through the
  # host fan-out (`AlertAffectedProject`) and matches only as a neighbour.
  defp owned_refs(alert), do: Enum.map(Map.get(alert, :owner_projects, []), &"project:#{&1}")

  @doc false
  def link(change_refs, alert_refs, graph, owned_refs) do
    c = topo(change_refs)
    a = topo(alert_refs)

    case Enum.find(c, &(&1 in a and &1 in owned_refs)) do
      nil -> neighbour(c, a, graph)
      shared -> {"direct", shared}
    end
  end

  # No identity match: take the strongest link left, which is topology — a ref
  # both sides name (the server, or the same project through the fan-out,
  # resolved to the host that carries it), else one inferred from the graph.
  defp neighbour(c, a, graph) do
    shared_server = Enum.find(c, &(&1 in a and String.starts_with?(&1, "server:")))
    shared_project = Enum.find(c, &(&1 in a and String.starts_with?(&1, "project:")))

    cond do
      shared_server -> {"neighbour", shared_server}
      shared_project -> {"neighbour", host_of(shared_project, a, graph) || shared_project}
      true -> inferred(c, a, graph)
    end
  end

  # The fan-out project runs on one of the alert's servers: the link reads as
  # the host ("deploy on a compute host before a host alert"), not the project.
  defp host_of("project:" <> project, a, graph) do
    for_result =
      for "server:" <> s <- a,
          MapSet.member?(EntityGraph.projects_on(graph, s), project) do
        "server:#{s}"
      end

    Enum.at(for_result, 0)
  end

  # Nothing shared: the graph connects them one hop apart.
  defp inferred(c, a, graph) do
    alert_projects = for "project:" <> p <- a, do: p
    alert_servers = for "server:" <> s <- a, do: s

    Enum.find_value(c, fn
      "server:" <> server ->
        hosted = EntityGraph.projects_on(graph, server)

        if Enum.any?(alert_projects, &MapSet.member?(hosted, &1)),
          do: {"neighbour", "server:#{server}"}

      "project:" <> project ->
        hosts = Map.get(graph.runs_on, project, MapSet.new())

        if Enum.any?(alert_servers, &MapSet.member?(hosts, &1)),
          do: {"neighbour", "project:#{project}"}
    end)
  end

  # B-2486: keep the EARLIEST of each run of signals for one (project,
  # version) within the collapse window; the later ones (a swap's start and
  # end, a retry) point at the same root, so the key does not churn.
  defp collapse(changes) do
    {versioned, plain} = Enum.split_with(changes, &version/1)

    roots =
      versioned
      |> Enum.group_by(&{project_ref(&1), version(&1)})
      |> Enum.flat_map(fn {_key, group} -> earliest(group) end)

    Enum.sort_by(plain ++ roots, &{&1.observed_at, &1.id})
  end

  defp earliest(group) do
    group
    |> Enum.sort_by(& &1.observed_at, DateTime)
    |> Enum.reduce({nil, []}, fn change, {first, roots} ->
      cond do
        first == nil ->
          {change, roots}

        DateTime.diff(change.observed_at, first.observed_at, :second) <= @collapse_window_s ->
          {first, roots}

        true ->
          {change, [first | roots]}
      end
    end)
    |> then(fn {first, roots} -> Enum.reverse([first | roots]) end)
  end

  # A version the build and the swap name the same way: the 12-char
  # artifact hash (`facts["artifact"]` on a build, `facts["target_version"]`
  # on a swap attempt). No version → never collapsed.
  defp version(%{facts: facts}) when is_map(facts) do
    case facts["target_version"] || facts["artifact"] do
      v when is_binary(v) and v != "" -> v
      _ -> nil
    end
  end

  defp version(_), do: nil

  defp project_ref(change), do: Enum.find(List.wrap(change.entities), &String.starts_with?(&1, "project:"))

  defp topo(refs) do
    Enum.filter(
      refs,
      &(String.starts_with?(&1, "project:") or String.starts_with?(&1, "server:"))
    )
  end
end

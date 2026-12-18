defmodule OpsCenter.Insight.Correlator.Rules.SharedSymptom do
  @moduledoc """
  B-2491 rule `shared_symptom`: the same error class on several replicas or
  several projects is one problem with one cause underneath.

  Two shapes, both seen for real:

    * **one project, every replica** — 2026-11-04, third_app got
      `nxdomain` on both VMs (a compute host + a compute host) for 3 days 19 hours. "All
      replicas affected" is itself the signal: the cause is something the
      replicas share (image, config, a dependency), not one host. Rooted at
      `project:<slug>`.
    * **several projects** — the same class across projects within
      30 minutes of each other. Rooted at the hosts they share
      (`server:<name>`), or `fleet` when they share none.

  Grouping (2026-11-07): a project with EVERY replica affected is its own
  situation; other projects join each other only when their failing replicas
  share a host. Fires when a group reaches 2+ replicas (distinct project ×
  server) OR 2+ projects. The error class is read from an observation's
  `metadata["error_class"]` (the `transport_error_class` log rule sets it), so
  only failures that were actually classified can join — two unrelated "error"
  lines never do. Root entities always include `error:<class>`, so one project
  with two failing classes is two situations.

  The edge points from a synthetic `symptom:<class>:<root>` node to each member,
  so even a single finding that already spans two replicas forms a situation.
  `numbers` carries what the scorer's `persistence` factor needs:
  `first_seen`, `replicas`, `replicas_total`, `all_replicas`.
  """

  @window_s 30 * 60

  @spec edges([map()], map(), [map()]) :: [map()]
  def edges(observations, graph, _changes \\ []) do
    observations
    |> Enum.filter(&is_binary(class(&1)))
    |> Enum.group_by(&class/1)
    |> Enum.flat_map(fn {class, group} ->
      group
      |> concurrent()
      |> units(graph)
      |> Enum.flat_map(&class_edges(class, &1, graph))
    end)
  end

  # Split one class's observations into the groups that become situations
  # (2026-11-07 review: example_app's unrelated single-VM nxdomain had joined
  # third_app's every-replica nxdomain, making it "2 projects, root fleet,
  # all_replicas=false", so the persistence P2 floor never applied):
  #
  #   * a project with EVERY replica affected (2+) is its own group — the
  #     strongest shape, and it must not be diluted by a neighbour;
  #   * the remaining projects (some replicas, or single-replica) join each
  #     other only when their failing replicas SHARE A HOST, which is the
  #     host-level shape ("DNS is broken on a compute host for everyone there").
  defp units(group, graph) do
    by_project =
      group
      |> Enum.flat_map(fn o -> Enum.map(o.projects, &{&1, o}) end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    {whole, rest} =
      Enum.split_with(by_project, fn {project, obs} ->
        servers = obs |> Enum.flat_map(&servers/1) |> Enum.uniq()
        total = graph.runs_on |> Map.get(project, MapSet.new()) |> MapSet.size()
        length(servers) >= 2 and length(servers) >= max(total, 2)
      end)

    Enum.map(whole, fn {_p, obs} -> Enum.uniq_by(obs, & &1.id) end) ++ host_components(rest)
  end

  # Union projects whose failing replicas share a server.
  defp host_components(rest) do
    rest
    |> Enum.map(fn {p, obs} ->
      %{projects: [p], obs: obs, servers: obs |> Enum.flat_map(&servers/1) |> MapSet.new()}
    end)
    |> Enum.reduce([], fn unit, comps ->
      {touching, apart} =
        Enum.split_with(comps, &(not MapSet.disjoint?(&1.servers, unit.servers)))

      merged =
        Enum.reduce(touching, unit, fn c, acc ->
          %{
            projects: acc.projects ++ c.projects,
            obs: acc.obs ++ c.obs,
            servers: MapSet.union(acc.servers, c.servers)
          }
        end)

      [merged | apart]
    end)
    |> Enum.map(&Enum.uniq_by(&1.obs, fn o -> o.id end))
  end

  defp class_edges(class, group, graph) do
    projects = group |> Enum.flat_map(& &1.projects) |> Enum.uniq() |> Enum.sort()
    replicas = group |> Enum.flat_map(&replicas/1) |> Enum.uniq()

    if length(replicas) >= 2 or length(projects) >= 2 do
      roots = roots(class, projects, group)
      total = replicas_total(projects, replicas, graph)

      numbers = %{
        "error_class" => class,
        "projects" => projects,
        "replicas" => length(replicas),
        "replicas_total" => total,
        "all_replicas" => length(projects) == 1 and length(replicas) >= total,
        "first_seen" =>
          group
          |> Enum.map(& &1.first_failed_at)
          |> Enum.reject(&is_nil/1)
          |> Enum.min(DateTime, fn -> nil end)
          |> iso(),
        "root" => roots
      }

      node = "symptom:#{class}:" <> Enum.join(roots, ",")
      Enum.map(group, &%{rule: "shared_symptom", from: node, to: &1.id, numbers: numbers})
    else
      []
    end
  end

  # Members of one class must be active together: within @window_s of the most
  # recently seen one. (Replicas inside ONE finding are concurrent by
  # construction.)
  defp concurrent(group) do
    latest =
      group
      |> Enum.map(&last_seen/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.max(DateTime, fn -> nil end)

    case latest do
      nil ->
        group

      t ->
        Enum.filter(
          group,
          &(is_nil(last_seen(&1)) or DateTime.diff(t, last_seen(&1), :second) <= @window_s)
        )
    end
  end

  defp roots(class, [project], _group), do: ["error:#{class}", "project:#{project}"]

  defp roots(class, projects, group) do
    by_project =
      Map.new(projects, fn p ->
        {p, group |> Enum.filter(&(p in &1.projects)) |> Enum.flat_map(&servers/1) |> MapSet.new()}
      end)

    shared = by_project |> Map.values() |> Enum.reduce(&MapSet.intersection/2) |> Enum.sort()

    case shared do
      [] -> ["error:#{class}", "fleet"]
      servers -> ["error:#{class}" | Enum.map(servers, &"server:#{&1}")]
    end
  end

  # How many replicas the project runs (graph), so "all replicas" can be told
  # from "some". Unknown topology → the affected count itself.
  defp replicas_total([project], replicas, graph) do
    case graph.runs_on |> Map.get(project, MapSet.new()) |> MapSet.size() do
      0 -> length(replicas)
      n -> n
    end
  end

  defp replicas_total(_projects, replicas, _graph), do: length(replicas)

  defp replicas(o) do
    known = for p <- o.projects, s <- servers(o), do: {p, s}

    # B-2500: a host that resolved to no server is still a replica — each
    # `unknown:<host>` entity counts, so it is not silently dropped from the
    # threshold (a finding that spans two replicas fires even when one of
    # them is unresolvable).
    unknown = for p <- o.projects, u <- unknowns(o), do: {p, u}

    if known == [] and unknown == [] do
      Enum.map(o.projects, &{&1, nil})
    else
      Enum.uniq(known ++ unknown)
    end
  end

  defp servers(o), do: for("server:" <> s <- o.entities, do: s)
  defp unknowns(o), do: for("unknown:" <> u <- o.entities, do: u)
  defp class(o), do: (o.metadata || %{})["error_class"]
  defp last_seen(o), do: Map.get(o, :last_seen_at) || o.first_failed_at

  defp iso(nil), do: nil
  defp iso(%DateTime{} = t), do: DateTime.to_iso8601(t)

  @doc false
  def window_s, do: @window_s
end

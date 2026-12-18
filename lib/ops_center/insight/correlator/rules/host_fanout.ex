defmodule OpsCenter.Insight.Correlator.Rules.HostFanout do
  @moduledoc """
  B-2480 rule `host_fanout`: a problem on a HOST, followed by symptoms on the
  projects that host runs, is one situation whose root candidate is the host.

  Root: an alert naming `server:<X>` whose category says the host itself is
  degraded (availability / capacity / database / platform). `host_updates`
  (pending reboots) and `security` (package CVEs) are excluded: they describe a
  host that is still serving, so they explain nothing about a project's errors.

  Symptom: an alert on a project with a replica on X (EntityGraph `runs_on`)
  whose category is availability / application / deploy, opened no earlier than
  5 min before the root and no later than 60 min after it. Edges point
  root → symptom; `numbers` carries the server and the lag in seconds.
  """

  alias OpsCenter.Insight.EntityGraph

  @root_categories ~w(availability capacity database platform)
  @symptom_categories ~w(availability application deploy)
  @lead_s 5 * 60
  @window_s 60 * 60

  @spec edges([map()], map(), [map()]) :: [map()]
  def edges(observations, graph, _changes \\ []) do
    for root <- observations,
        root.category in @root_categories,
        server <- servers(root),
        hosted = EntityGraph.projects_on(graph, server),
        symptom <- observations,
        symptom.id != root.id,
        symptom.category in @symptom_categories,
        servers(symptom) == [],
        Enum.any?(symptom.projects, &MapSet.member?(hosted, &1)),
        lag = lag(root, symptom),
        is_integer(lag) and lag >= -@lead_s and lag <= @window_s do
      %{
        rule: "host_fanout",
        from: root.id,
        to: symptom.id,
        numbers: %{"server" => server, "lag_s" => lag}
      }
    end
  end

  defp servers(o), do: for("server:" <> s <- o.entities, do: s)

  defp lag(%{first_failed_at: %DateTime{} = r}, %{first_failed_at: %DateTime{} = s}), do: DateTime.diff(s, r, :second)

  defp lag(_, _), do: nil
end

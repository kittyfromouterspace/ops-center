defmodule OpsCenter.Insight.Correlator.Rules.DbShared do
  @moduledoc """
  B-2494 rule `db_shared`: a problem on a DATABASE path (PgBouncer, Patroni,
  connection pressure, a wedged transaction), followed by symptoms on the
  projects that use that database, is one situation whose root candidate is
  the database.

  Root: an alert in category `database` whose metadata names the database(s):
  `databases` (a list, e.g. `pg_bouncer_pool_wedged`), `database` or
  `database_name`. When the root also names a `server` (a pooler is per host),
  only symptoms on projects running on that server count: a wedged pool on
  a build host refuses a build host's VMs, not the project's replicas elsewhere.

  Symptom: an alert or log finding on a project that uses the database
  (EntityGraph `used_by`), in category availability / application / deploy,
  opened no earlier than 5 min before the root and no later than 60 min after
  it. The same window as `host_fanout`.

  The 2026-11-01 replay: `pg_bouncer_pool_wedged` on a build host (databases
  `example_app`) at 05:24 and a example_app `connection_failure` log finding at
  06:20 form one situation rooted at `database:example_app`. ops_center's
  connection failures in the same hour use another database and stay out.
  """

  alias OpsCenter.Insight.EntityGraph

  @symptom_categories ~w(availability application deploy)
  @lead_s 5 * 60
  @window_s 60 * 60

  @spec edges([map()], map(), [map()]) :: [map()]
  def edges(observations, graph, _changes \\ []) do
    for root <- observations,
        root.category == "database",
        db <- databases(root),
        users = EntityGraph.projects_using(graph, db),
        MapSet.size(users) > 0,
        scoped = scope(users, root, graph),
        symptom <- observations,
        symptom.id != root.id,
        symptom.category in @symptom_categories,
        project = Enum.find(symptom.projects, &MapSet.member?(scoped, &1)),
        project != nil,
        lag = lag(root, symptom),
        is_integer(lag) and lag >= -@lead_s and lag <= @window_s do
      %{
        rule: "db_shared",
        from: root.id,
        to: symptom.id,
        numbers: %{
          "database" => db,
          "project" => project,
          "server" => root.metadata["server"],
          "lag_s" => lag
        }
      }
    end
  end

  @doc "The database names an alert's metadata carries (pure)."
  @spec databases(map()) :: [String.t()]
  def databases(%{metadata: meta}) when is_map(meta) do
    [meta["databases"], meta["database"], meta["database_name"]]
    |> List.flatten()
    |> Enum.filter(&(is_binary(&1) and &1 not in ["", "unknown"]))
    |> Enum.uniq()
  end

  def databases(_), do: []

  # A pooler-on-a-host root only explains that host's replicas.
  defp scope(users, %{metadata: %{"server" => server}}, graph) when is_binary(server) do
    MapSet.intersection(users, EntityGraph.projects_on(graph, server))
  end

  defp scope(users, _root, _graph), do: users

  defp lag(%{first_failed_at: %DateTime{} = r}, %{first_failed_at: %DateTime{} = s}), do: DateTime.diff(s, r, :second)

  defp lag(_, _), do: nil
end

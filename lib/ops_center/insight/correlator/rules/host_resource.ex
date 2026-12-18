defmodule OpsCenter.Insight.Correlator.Rules.HostResource do
  @moduledoc """
  B-2624 rule `host_resource`: a host's data path or capacity alert, plus a
  resource-exhaustion error on the SAME host, is one situation rooted at the
  host.

  The case it exists for: a compute host's rpool is shared by /var/log,
  /var/lib/patroni (the raft journal) and the nightly Meilisearch receive.
  Three nights running (11-06 05:25, 11-07 04:34, 11-08 04:57Z), the receive
  took var/log + var/lib to ENOSPC, rsyslogd logged `No space left on
  device`, and Patroni dropped out of the majority. Each piece was on the board,
  but nothing linked them, so the replay (B-2621) scored all three at P4.

  Root: an alert in category `database` or `capacity` that names `server:X`
  (Patroni, PgBouncer, host storage pressure…).

  Symptom: a log finding on X (its hosts resolve to `server:X`) whose error
  class is a resource class (`enospc`, `eacces`), starting no earlier than 60
  min before the root and at any time after it. Both are on the board, so the
  root is still open: what matters is that they CO-OCCUR on one host.
  Exhaustion often comes first, hence the lookback. There is no forward limit
  because a long-open root (a Patroni alert open since 11-05 20:01) must
  still link to a fresh ENOSPC on 11-08.
  """

  @root_categories ~w(database capacity)
  @resource_classes ~w(enospc eacces)
  # How long before the root a resource error may have started.
  @window_s 60 * 60

  @spec edges([map()], map(), [map()]) :: [map()]
  def edges(observations, _graph, _changes \\ []) do
    for root <- observations,
        root.category in @root_categories,
        server <- servers(root),
        symptom <- observations,
        symptom.id != root.id,
        String.starts_with?(symptom.id, "lf-"),
        server in servers(symptom),
        class = Enum.find(classes(symptom), &(&1 in @resource_classes)),
        class != nil,
        lag = lag(root, symptom),
        is_integer(lag) and lag >= -@window_s do
      %{
        rule: "host_resource",
        from: root.id,
        to: symptom.id,
        numbers: %{"server" => server, "error_class" => class, "lag_s" => lag}
      }
    end
  end

  defp servers(o), do: for("server:" <> s <- o.entities, do: s)
  defp classes(o), do: for("error:" <> c <- o.entities, do: c)

  defp lag(%{first_failed_at: %DateTime{} = r}, %{first_failed_at: %DateTime{} = s}), do: DateTime.diff(s, r, :second)

  defp lag(_, _), do: nil
end

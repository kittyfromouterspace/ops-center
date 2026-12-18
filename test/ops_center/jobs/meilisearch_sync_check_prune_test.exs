defmodule OpsCenter.Jobs.MeilisearchSyncCheckPruneTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.IndexReplicaState
  alias OpsCenter.Jobs.MeilisearchSyncCheck, as: Check

  # B-168: a decommissioned host's last row lingered on /drift forever because
  # the per-tick upsert only ever touches in-topology servers. The prune reaps
  # rows for servers that have left the topology.
  defp seed(server, count) do
    {:ok, row} =
      IndexReplicaState.upsert(
        %{
          server_name: server,
          doc_count: count,
          is_indexing: false,
          observed_at: DateTime.utc_now(),
          meili_role: :standalone
        },
        authorize?: false
      )

    row
  end

  defp server_names do
    {:ok, rows} = IndexReplicaState.list(authorize?: false)
    rows |> Enum.map(& &1.server_name) |> Enum.sort()
  end

  test "destroys rows for servers no longer in the topology, keeps current ones" do
    Enum.each([{"server1", 100}, {"server2", 200}, {"server4", 300}, {"server5", 400}], fn {s, c} ->
      seed(s, c)
    end)

    Check.prune_departed_replica_states(["server4", "server5"])

    assert server_names() == ["server4", "server5"]
  end

  test "no-op when every row is still in the topology" do
    seed("server4", 300)
    seed("server5", 400)

    Check.prune_departed_replica_states(["server4", "server5"])

    assert server_names() == ["server4", "server5"]
  end
end

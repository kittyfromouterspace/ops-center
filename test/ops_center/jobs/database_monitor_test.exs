defmodule OpsCenter.Jobs.DatabaseMonitorTest do
  @moduledoc """
  B-156: DatabaseMonitor prunes registry rows for databases that vanished from
  the catalog, so a dropped DB doesn't linger on /drift with its last-known size
  (cafemanager/ops_center_recover/project_a/old_app_prod, 2026-06-11).
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Database
  alias OpsCenter.Jobs.DatabaseMonitor

  defp create_db(name) do
    Database
    |> Ash.Changeset.for_create(:create, %{name: name, status: :online}, authorize?: false)
    |> Ash.create!()
  end

  test "prunes a registry row whose database vanished from the catalog; keeps live ones" do
    {:ok, before} = Ash.read(Database, authorize?: false)
    live = MapSet.new(before, & &1.name)

    ghost = "ghost-#{System.unique_integer([:positive])}"
    create_db(ghost)

    # The live catalog set excludes the ghost → it should be pruned, and only it.
    assert 1 = DatabaseMonitor.prune_vanished(live)

    {:ok, after_rows} = Ash.read(Database, authorize?: false)
    names = MapSet.new(after_rows, & &1.name)

    refute MapSet.member?(names, ghost)
    assert MapSet.subset?(live, names), "pre-existing live rows must be untouched"
  end

  test "no-op when every registry row is still in the catalog" do
    {:ok, before} = Ash.read(Database, authorize?: false)

    name = "live-#{System.unique_integer([:positive])}"
    create_db(name)

    live = before |> MapSet.new(& &1.name) |> MapSet.put(name)

    assert 0 = DatabaseMonitor.prune_vanished(live)

    {:ok, after_rows} = Ash.read(Database, authorize?: false)
    assert Enum.any?(after_rows, &(&1.name == name))
  end

  describe "B-2612: primary_server_id from the confirmed Patroni leader" do
    alias OpsCenter.Factory

    defp cluster(leader, members, confirmed? \\ true) do
      {:ok, %{leader_view: confirmed?, quorum: confirmed? && %{leader: leader}, members: members}}
    end

    defp member(name, host), do: %{"member" => name, "host" => host, "role" => "replica"}

    test "leader_server/2: by member name, then by the member's WireGuard host; nil without a confirmed leader" do
      servers = [%{name: "server4"}, %{name: "server5"}]

      assert %{name: "server5"} = DatabaseMonitor.leader_server(cluster("server5", []), servers)

      # a member named differently from its server: matched by host IP
      host = OpsCenter.Topology.wireguard_ip("server4")

      assert %{name: "server4"} =
               DatabaseMonitor.leader_server(cluster("pg-a", [member("pg-a", host)]), servers)

      assert nil == DatabaseMonitor.leader_server(cluster("server5", [], false), servers)
      # a leader named without majority confirmation is not trusted
      assert nil ==
               DatabaseMonitor.leader_server(
                 {:ok, %{leader_view: false, quorum: %{leader: "server5"}, members: []}},
                 servers
               )

      assert nil ==
               DatabaseMonitor.leader_server(
                 cluster("pg-x", [member("pg-x", "10.9.9.9")]),
                 servers
               )

      assert nil == DatabaseMonitor.leader_server({:error, :unreachable}, servers)
    end

    test "record_primary/1 points every row at the leader, only on change, and never blanks it" do
      n = System.unique_integer([:positive])
      leader = Factory.create!(:server, %{name: "pgl-#{n}"})
      db1 = create_db("pdb1-#{n}")
      db2 = create_db("pdb2-#{n}")

      changed = DatabaseMonitor.record_primary(cluster(leader.name, []))
      assert changed >= 2

      for d <- [db1, db2] do
        assert Ash.get!(Database, d.id, authorize?: false).primary_server_id == leader.id
      end

      # again: nothing to change
      assert DatabaseMonitor.record_primary(cluster(leader.name, [])) == 0

      # no quorum / unreachable: rows keep their primary
      assert DatabaseMonitor.record_primary(cluster(leader.name, [], false)) == 0
      assert DatabaseMonitor.record_primary({:error, :unreachable}) == 0
      assert Ash.get!(Database, db1.id, authorize?: false).primary_server_id == leader.id
    end
  end
end

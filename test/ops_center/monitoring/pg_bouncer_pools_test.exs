defmodule OpsCenter.Monitoring.PgBouncerPoolsTest do
  @moduledoc """
  B-2252 — the shared "is this host's pooler wedged?" core. The fixtures are the
  measured 2026-10-25 leader view during the server4 incident: server4 held 0
  example_app backends while server5 (loopback), server6 and server7 held theirs.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Monitoring.PgBouncerPools

  @now ~U[2026-10-25 10:17:00Z]

  # The leader view as measured (datname, client_addr, count), leader = server5.
  @incident_rows [
    {"example_app", "10.80.6.1", 50},
    {"example_app", "10.80.7.1", 50},
    {"example_app", "127.0.0.1", 49},
    {"example_app", "10.80.5.1", 10},
    {"blog", "10.80.4.1", 21},
    {"blog", "127.0.0.1", 11},
    # a psql over the unix socket on the leader: no address, not a pooler
    {"example_app", nil, 1}
  ]

  defp replica(project_id, server_id, opts \\ []) do
    %{
      project_id: project_id,
      server_id: server_id,
      last_heartbeat_at: Keyword.get(opts, :at, @now),
      app_last_heartbeat_at: Keyword.get(opts, :app_at)
    }
  end

  @projects [
    %{id: "p-mm", slug: "example_app", database_name: "example_app"},
    %{id: "p-blog", slug: "blog", database_name: "blog"},
    %{id: "p-ba", slug: "build_agent", database_name: "none"}
  ]
  @servers [
    %{id: "s4", name: "server4"},
    %{id: "s5", name: "server5"},
    %{id: "s6", name: "server6"},
    %{id: "s7", name: "server7"}
  ]

  describe "server_for_addr/2" do
    test "maps a WireGuard pooler address to its server by ordinal" do
      assert PgBouncerPools.server_for_addr("10.80.4.1", "server5") == "server4"
      assert PgBouncerPools.server_for_addr("10.80.12.1", "server5") == "server12"
    end

    test "loopback is the leader's own pooler" do
      assert PgBouncerPools.server_for_addr("127.0.0.1", "server5") == "server5"
      assert PgBouncerPools.server_for_addr("::1", "server4") == "server4"
    end

    test "nil (unix socket), non-.1 hosts and off-mesh addresses are not poolers" do
      assert PgBouncerPools.server_for_addr(nil, "server5") == nil
      assert PgBouncerPools.server_for_addr("10.80.4.7", "server5") == nil
      assert PgBouncerPools.server_for_addr("172.20.4.177", "server5") == nil
      assert PgBouncerPools.server_for_addr("10.80.x.1", "server5") == nil
    end
  end

  describe "server_for_addr/2 with a non-default mesh prefix" do
    # Mutates global :topology config, so this module's async: true is unsafe
    # for it; the value is restored and only the WireGuard prefix differs.
    setup do
      prev = Application.get_env(:ops_center, :topology)

      Application.put_env(
        :ops_center,
        :topology,
        Keyword.put(prev || [], :wireguard_prefix, "10.77")
      )

      on_exit(fn ->
        if prev,
          do: Application.put_env(:ops_center, :topology, prev),
          else: Application.delete_env(:ops_center, :topology)
      end)
    end

    test "follows the configured WireGuard prefix" do
      assert PgBouncerPools.server_for_addr("10.77.4.1", "server5") == "server4"
      assert PgBouncerPools.server_for_addr("10.80.4.1", "server5") == nil
    end
  end

  describe "backend_counts/2" do
    test "sums loopback and the leader's own WG address into the leader" do
      counts = PgBouncerPools.backend_counts(@incident_rows, "server5")

      assert counts[{"example_app", "server5"}] == 59
      assert counts[{"example_app", "server6"}] == 50
      assert counts[{"blog", "server4"}] == 21
      refute Map.has_key?(counts, {"example_app", "server4"})
    end
  end

  describe "expected_pools/4" do
    test "a fresh replica of a project with a database expects a pool on its server" do
      expected =
        PgBouncerPools.expected_pools(
          [replica("p-mm", "s4"), replica("p-blog", "s4")],
          @projects,
          @servers,
          @now
        )

      assert MapSet.equal?(
               expected,
               MapSet.new([{"example_app", "server4"}, {"blog", "server4"}])
             )
    end

    test "build_agent maps to the ops_center database (build_agent_writer)" do
      expected = PgBouncerPools.expected_pools([replica("p-ba", "s7")], @projects, @servers, @now)

      assert MapSet.member?(expected, {"ops_center", "server7"})
    end

    test "a replica whose heartbeat is stale is not expected to hold a pool" do
      stale = DateTime.shift(@now, minute: -10)

      expected =
        PgBouncerPools.expected_pools(
          [replica("p-mm", "s4", at: stale)],
          @projects,
          @servers,
          @now
        )

      assert MapSet.size(expected) == 0
    end

    # B-2334, 2026-10-27: other_app crash-looped at boot on server4. The
    # host pump kept the VM clock fresh; the app clock stopped when the app died.
    test "a VM that is up but whose app is dead is not expected to hold a pool" do
      expected =
        PgBouncerPools.expected_pools(
          [replica("p-mm", "s4", at: @now, app_at: DateTime.shift(@now, hour: -5))],
          @projects,
          @servers,
          @now
        )

      assert MapSet.size(expected) == 0
    end

    test "a live app is expected to hold a pool, even when the VM clock lags" do
      expected =
        PgBouncerPools.expected_pools(
          [replica("p-mm", "s4", at: DateTime.shift(@now, minute: -10), app_at: @now)],
          @projects,
          @servers,
          @now
        )

      assert MapSet.member?(expected, {"example_app", "server4"})
    end

    test "a replica that never sent an app heartbeat falls back to the VM clock" do
      expected =
        PgBouncerPools.expected_pools(
          [replica("p-mm", "s4", app_at: nil)],
          @projects,
          @servers,
          @now
        )

      assert MapSet.member?(expected, {"example_app", "server4"})
    end

    test "the crash-loop shape end to end: 0 backends from a dead app's host is not a wedge" do
      counts = %{{"example_app", "server5"} => 29}

      expected =
        PgBouncerPools.expected_pools(
          [
            replica("p-mm", "s4", at: @now, app_at: DateTime.shift(@now, hour: -5)),
            replica("p-mm", "s5", app_at: @now)
          ],
          @projects,
          @servers,
          @now
        )

      assert PgBouncerPools.wedged(counts, expected) == []
    end

    test "an unknown project or server contributes nothing" do
      expected =
        PgBouncerPools.expected_pools(
          [replica("p-x", "s4"), replica("p-mm", "s99")],
          @projects,
          @servers,
          @now
        )

      assert MapSet.size(expected) == 0
    end
  end

  describe "wedged/2 — the incident" do
    test "server4's example_app pool at 0 while peers hold theirs is wedged; blog on server4 is not" do
      counts = PgBouncerPools.backend_counts(@incident_rows, "server5")

      expected =
        MapSet.new([{"example_app", "server4"}, {"blog", "server4"}, {"example_app", "server5"}])

      assert [w] = PgBouncerPools.wedged(counts, expected)
      assert w.server == "server4"
      assert w.databases == ["example_app"]
      assert w.peer_backends == %{"example_app" => 159}
      refute w.fleet_wide?
    end

    test "zero everywhere is NOT a pooler wedge — the leader does not accept the DB at all" do
      expected = MapSet.new([{"example_app", "server4"}, {"example_app", "server5"}])

      assert PgBouncerPools.wedged(%{}, expected) == []
    end

    test "a database no host's VMs use is never reported" do
      counts = %{{"example_app", "server5"} => 50}

      assert PgBouncerPools.wedged(counts, MapSet.new()) == []
    end

    test "several hosts wedged in one tick are flagged fleet_wide" do
      counts = %{{"example_app", "server7"} => 50}

      expected =
        MapSet.new([
          {"example_app", "server4"},
          {"example_app", "server5"},
          {"example_app", "server7"}
        ])

      wedged = PgBouncerPools.wedged(counts, expected)
      assert Enum.map(wedged, & &1.server) == ["server4", "server5"]
      assert Enum.all?(wedged, & &1.fleet_wide?)
    end

    test "all of a host's wedged databases land in ONE entry (one restart fixes them all)" do
      counts = %{{"example_app", "server5"} => 50, {"blog", "server5"} => 10}
      expected = MapSet.new([{"example_app", "server4"}, {"blog", "server4"}])

      assert [%{server: "server4", databases: ["blog", "example_app"]}] =
               PgBouncerPools.wedged(counts, expected)
    end
  end
end

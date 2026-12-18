defmodule OpsCenter.Monitoring.Rules.DuplicateObservedIpTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.DuplicateObservedIp

  @now ~U[2026-06-04 12:00:00Z]

  # Plain-struct fixtures — `findings/2` is pure, so we feed it the shapes
  # the Ash reads return without touching the DB.
  defp project(id, slug), do: %{id: id, slug: slug}
  defp server(id, name), do: %{id: id, name: name}

  defp replica(project_id, server_id, ip, heartbeat_age_s, placement \\ "default") do
    %{
      project_id: project_id,
      server_id: server_id,
      placement_name: placement,
      observed_ip: ip,
      last_heartbeat_at: DateTime.shift(@now, second: -heartbeat_age_s)
    }
  end

  defp data(overrides) do
    Map.merge(%{replicas: [], projects: [], servers: []}, Map.new(overrides))
  end

  describe "findings/2 — collision detection" do
    test "fires when two projects share an IP on one server" do
      d =
        data(
          projects: [project("p_blog", "blog"), project("p_ba", "build_agent")],
          servers: [server("s1", "server1")],
          replicas: [
            replica("p_blog", "s1", "172.20.1.11", 5),
            replica("p_ba", "s1", "172.20.1.11", 5)
          ]
        )

      assert [%Finding{} = f] = DuplicateObservedIp.findings(d, @now)
      assert f.scope_key == "server1:172.20.1.11"
      assert f.severity == :critical
      assert f.metadata["server"] == "server1"
      assert f.metadata["observed_ip"] == "172.20.1.11"
      assert f.metadata["projects"] == ["blog", "build_agent"]
    end

    test "does not fire when each project has a distinct IP" do
      d =
        data(
          projects: [project("p_blog", "blog"), project("p_ba", "build_agent")],
          servers: [server("s1", "server1")],
          replicas: [
            replica("p_blog", "s1", "172.20.1.20", 5),
            replica("p_ba", "s1", "172.20.1.11", 5)
          ]
        )

      assert [] = DuplicateObservedIp.findings(d, @now)
    end

    test "same IP on DIFFERENT servers is not a collision" do
      d =
        data(
          projects: [project("p_blog", "blog"), project("p_mm", "example_app")],
          servers: [server("s1", "server1"), server("s2", "server2")],
          replicas: [
            replica("p_blog", "s1", "172.20.1.10", 5),
            replica("p_mm", "s2", "172.20.1.10", 5)
          ]
        )

      assert [] = DuplicateObservedIp.findings(d, @now)
    end

    # B-1437: this is the case the rule used to exclude BY DESIGN, and the
    # exclusion is what kept it silent through the server7 outage. Pre-B-409 a
    # project had one VM per server so a same-project duplicate could only be a
    # transient; co-located placements made it a real, and reachable, collision.
    test "fires when two PLACEMENTS of one project share an IP (the co-located case)" do
      d =
        data(
          projects: [project("p_mm", "example_app")],
          servers: [server("s7", "server7")],
          replicas: [
            replica("p_mm", "s7", "172.20.7.44", 5, "build"),
            replica("p_mm", "s7", "172.20.7.44", 5, "parse")
          ]
        )

      assert [%Finding{} = f] = DuplicateObservedIp.findings(d, @now)
      assert f.scope_key == "server7:172.20.7.44"
      assert f.severity == :critical
      assert f.metadata["projects"] == ["example_app"]
      assert f.metadata["placements"] == ["build", "parse"]
      # The operator needs the placement labels: both VMs carry the same slug.
      assert f.message =~ "build, parse"
      assert f.message =~ "2 VMs"
    end

    test "co-located placements on DISTINCT IPs are the normal case and do not fire" do
      d =
        data(
          projects: [project("p_mm", "example_app")],
          servers: [server("s4", "server4")],
          replicas: [
            replica("p_mm", "s4", "172.20.4.165", 5, "default"),
            replica("p_mm", "s4", "172.20.4.171", 5, "ingest")
          ]
        )

      assert [] = DuplicateObservedIp.findings(d, @now)
    end

    test "ignores stale heartbeats (a reaped VM's leftover row)" do
      d =
        data(
          projects: [project("p_blog", "blog"), project("p_ba", "build_agent")],
          servers: [server("s1", "server1")],
          replicas: [
            replica("p_blog", "s1", "172.20.1.11", 5),
            # build_agent's old row is stale → not a live collision
            replica("p_ba", "s1", "172.20.1.11", 600)
          ]
        )

      assert [] = DuplicateObservedIp.findings(d, @now)
    end

    test "ignores rows with no observed_ip" do
      d =
        data(
          projects: [project("p_blog", "blog"), project("p_ba", "build_agent")],
          servers: [server("s1", "server1")],
          replicas: [
            replica("p_blog", "s1", nil, 5),
            replica("p_ba", "s1", nil, 5)
          ]
        )

      assert [] = DuplicateObservedIp.findings(d, @now)
    end
  end
end

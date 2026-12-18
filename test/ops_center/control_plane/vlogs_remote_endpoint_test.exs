defmodule OpsCenter.ControlPlane.VlogsRemoteEndpointTest do
  @moduledoc """
  B-317 — cross-host log federation must point at the address VictoriaLogs
  actually serves HTTP on.

  VictoriaLogs binds two listeners to two *different* addresses:

      victorialogs_listen:        {{ fc_bridge_ip }}:9428   <- HTTP query API
      victorialogs_syslog_listen: {{ wireguard_ip }}:5140   <- syslog ingest

  `maybe_put_remote_vlogs/2` combined the WireGuard address with the HTTP port,
  so every generated endpoint pointed somewhere nothing listened. Cross-host log
  queries therefore failed for the entire life of the feature, silently: the
  fan-out is partial-tolerant, and the two hosts that DID answer did so over
  erpc, not this HTTP path.

  `async: false` — these tests set application env that `configured_servers/0`
  reads globally.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.ConfigHash
  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.FleetStatus
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Topology

  @hash String.duplicate("e", 64)

  setup do
    prev = Application.get_env(:ops_center, FirecrackerManager, [])

    fleet = ~w(server4 server5 server6 server7)
    hosts = Map.new(fleet, &{&1, Topology.fc_bridge_ip(&1)})

    Application.put_env(:ops_center, FirecrackerManager, Keyword.put(prev, :hosts, hosts))
    on_exit(fn -> Application.put_env(:ops_center, FirecrackerManager, prev) end)

    :ok
  end

  defp endpoints_for(target_servers) do
    for s <- target_servers, do: Factory.create!(:server, %{name: s})

    project =
      Factory.create!(:project, %{
        slug: "b317-#{System.unique_integer([:positive])}",
        port: 4000,
        network_id: nil,
        target_servers: target_servers
      })

    EnvBuilder.build_map(project, hd(target_servers), artifact_hash: @hash)
  end

  describe "VICTORIALOGS_REMOTE_ENDPOINTS addressing" do
    test "uses the peer's fc-bridge IP — the address the HTTP API listens on" do
      env = endpoints_for(["server4", "server5"])
      endpoints = env["VICTORIALOGS_REMOTE_ENDPOINTS"]

      assert endpoints, "a project not targeting every host must get remote endpoints"

      # server6 + server7 are the non-targeted hosts.
      assert endpoints =~ "server6=http://#{Topology.fc_bridge_ip("server6")}:9428"
      assert endpoints =~ "server7=http://#{Topology.fc_bridge_ip("server7")}:9428"
    end

    test "never emits a WireGuard address on the HTTP port — the original defect" do
      env = endpoints_for(["server4", "server5"])
      endpoints = env["VICTORIALOGS_REMOTE_ENDPOINTS"]

      for s <- ~w(server6 server7) do
        wg = Topology.wireguard_ip(s)

        refute endpoints =~ "#{wg}:9428",
               """
               Endpoint points at #{wg}:9428.

               VictoriaLogs serves HTTP on the FC-BRIDGE address; on the WireGuard
               address it only listens for syslog on :5140. Nothing listens on
               <wireguard_ip>:9428, so this endpoint can never connect. See B-317.
               """
      end
    end

    test "remote endpoints agree with the LOCAL VICTORIALOGS_URL scheme" do
      # Local and remote both name a VictoriaLogs HTTP API. They disagreed for
      # the life of the feature — local used the fc-bridge IP and worked, remote
      # used the WireGuard IP and did not. Any future change must move both.
      env = endpoints_for(["server4"])

      assert env["VICTORIALOGS_URL"] == "http://#{Topology.fc_bridge_ip("server4")}:9428"

      for {name, url} <- parse_endpoints(env["VICTORIALOGS_REMOTE_ENDPOINTS"]) do
        assert url == "http://#{Topology.fc_bridge_ip(name)}:9428"
      end
    end

    test "a project targeting the whole fleet gets no remote endpoints" do
      env = endpoints_for(~w(server4 server5 server6 server7))
      refute Map.has_key?(env, "VICTORIALOGS_REMOTE_ENDPOINTS")
    end
  end

  describe "the endpoint list is excluded from ConfigHash" do
    test "the key really is emitted — so the exclusion test can't pass vacuously" do
      env = endpoints_for(["server4", "server5"])
      assert Map.has_key?(env, "VICTORIALOGS_REMOTE_ENDPOINTS")
    end

    test "but it does not reach the hashed canonical" do
      for s <- ~w(server4 server5), do: Factory.create!(:server, %{name: s})

      project =
        Factory.create!(:project, %{
          slug: "b317-hash-#{System.unique_integer([:positive])}",
          port: 4000,
          network_id: nil,
          target_servers: ["server4", "server5"]
        })

      {:ok, canonical} = ConfigHash.canonical(project)

      refute Jason.encode!(canonical) =~ "VICTORIALOGS_REMOTE_ENDPOINTS",
             """
             VICTORIALOGS_REMOTE_ENDPOINTS reached desired_config_hash.

             Correcting its address moves the rendered env for 7 of 8 projects
             at once, restarting nearly every VM in the fleet to deliver a log
             READ endpoint. The rolling gate does not serialize that across
             projects, and concurrent doubled VMs have already caused a
             host-global OOM (2026-06-22). See EnvBuilder.hash_excluded_keys/0.
             """
    end

    test "the exclusion list is exactly what we think it is" do
      # An excluded key is invisible to drift detection, so this list growing
      # silently is how a genuinely load-bearing value stops being enforced.
      # Changing it should require changing this test, deliberately.
      assert Enum.sort(EnvBuilder.hash_excluded_keys()) ==
               Enum.sort(~w(RELEASE_NODE_PREFIX CLUSTER_ADDR_PREFIX VICTORIALOGS_REMOTE_ENDPOINTS))
    end

    test "it still composes the self-naming keys" do
      for key <- EnvBuilder.self_naming_keys() do
        assert key in EnvBuilder.hash_excluded_keys()
      end
    end
  end

  describe "partial fan-out must be visible (B-317)" do
    test "a clean fan-out adds no noise" do
      assert FleetStatus.partial_coverage_note([]) == ""
    end

    test "unreachable sources are NAMED, not swallowed" do
      note =
        FleetStatus.partial_coverage_note([
          {"server7", :econnrefused},
          {"server6", :timeout}
        ])

      assert note =~ "PARTIAL RESULT"
      assert note =~ "server6"
      assert note =~ "server7"

      # The specific wrong inference this defect produced: an agent read an
      # empty result as "server6/server7 are not shipping logs" when in fact
      # nothing had asked them successfully.
      assert note =~ "absence here is not evidence of absence"
    end

    # B-3238: the 2026-11-29 false alarm — an invalid query (a pipe inside the
    # AND-ed filter's parentheses) was rejected by EVERY host with HTTP 400 and
    # rendered as four unreachable hosts.
    test "a source that rejected the query is reported as a rejection, not as unreachable" do
      body = ~s[cannot parse query: unexpected token "|"]

      note =
        FleetStatus.partial_coverage_note([
          {:"ops_center_a@10.10.1.170", {:http, 400, body}},
          {"server6", {:http, 400, body}}
        ])

      assert note =~ "QUERY REJECTED"
      assert note =~ "HTTP 400"
      assert note =~ "server6"
      assert note =~ "cannot parse query"
      refute note =~ "unreachable"
      refute note =~ "PARTIAL RESULT"
    end

    test "a mix of rejected and unreachable sources names each in its own class" do
      note =
        FleetStatus.partial_coverage_note([
          {"server6", {:http, 400, "bad query"}},
          {"server7", :timeout}
        ])

      assert note =~ "QUERY REJECTED by VictoriaLogs (HTTP 400) on 1 source(s): server6"
      assert note =~ "PARTIAL RESULT — 1 log source(s) unreachable: server7"
    end

    test "a 5xx is still a failed source, not a rejection" do
      refute FleetStatus.query_rejected?({"server6", {:http, 502, "bad gateway"}})
      assert FleetStatus.query_rejected?({"server6", {:http, 400, "x"}})
      refute FleetStatus.query_rejected?({"server6", :econnrefused})
    end
  end

  defp parse_endpoints(nil), do: []

  defp parse_endpoints(str) do
    str
    |> String.split(",", trim: true)
    |> Enum.map(fn pair ->
      [name, url] = String.split(pair, "=", parts: 2)
      {name, url}
    end)
  end
end

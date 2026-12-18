defmodule OpsCenter.Infrastructure.FirecrackerManagerTopologyTest do
  @moduledoc """
  B-171: FirecrackerManager resolves per-server facts from `OpsCenter.Topology`
  when explicit `:fusebox_mgmt_ips`/`:fc_bridge_ips`/`:wireguard_ips` config
  misses a server, while explicit config still wins. Also covers the
  generalised fc-bridge-gateway → WireGuard-IP host mapping.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.FirecrackerManager, as: FC

  setup do
    prev = Application.get_env(:ops_center, FC, [])

    # Pin a non-production scheme for server1 to prove explicit config wins.
    Application.put_env(
      :ops_center,
      FC,
      Keyword.put(prev, :fusebox_mgmt_ips, %{"server1" => "10.10.100.1"})
    )

    on_exit(fn -> Application.put_env(:ops_center, FC, prev) end)
    :ok
  end

  describe "fusebox_mgmt_ip/1" do
    test "explicit config wins over the derived value" do
      assert FC.fusebox_mgmt_ip("server1") == "10.10.100.1"
    end

    test "falls back to Topology for an unconfigured serverN" do
      assert FC.fusebox_mgmt_ip("server4") == "10.80.4.1"
      assert FC.fusebox_node("server4") == :"fusebox@10.80.4.1"
    end

    test "returns nil for a non-serverN name with no config" do
      assert FC.fusebox_mgmt_ip("ghost-server") == nil
    end
  end

  describe "fc_bridge_ip/1 and wireguard_ip/1 fallback" do
    test "legacy server1/server2 defaults still resolve" do
      assert FC.fc_bridge_ip("server1") == "172.20.1.1"
      assert FC.fc_bridge_ip("server2") == "172.20.2.1"
    end

    test "new serverN derives from Topology" do
      assert FC.fc_bridge_ip("server4") == "172.20.4.1"
      assert FC.fc_bridge_ip("server5") == "172.20.5.1"
      assert FC.wireguard_ip("server4") == "10.80.4.1"
    end
  end

  describe "fusebox_node_for_host/1" do
    test "maps an fc-bridge gateway to the server's WireGuard node" do
      assert FC.fusebox_node_for_host("172.20.1.1") == :"fusebox@10.80.1.1"
      assert FC.fusebox_node_for_host("172.20.2.1") == :"fusebox@10.80.2.1"
      assert FC.fusebox_node_for_host("172.20.4.1") == :"fusebox@10.80.4.1"
      assert FC.fusebox_node_for_host("172.20.5.1") == :"fusebox@10.80.5.1"
    end

    test "passes through addresses that aren't fc-bridge gateways" do
      assert FC.fusebox_node_for_host("10.80.2.1") == :"fusebox@10.80.2.1"
      assert FC.fusebox_node_for_host("172.20.1.18") == :"fusebox@172.20.1.18"
    end
  end
end

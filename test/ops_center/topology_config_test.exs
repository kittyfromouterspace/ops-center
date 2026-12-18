defmodule OpsCenter.TopologyConfigTest do
  # async: false — exercises the :topology application config.
  use ExUnit.Case, async: false

  alias OpsCenter.Topology

  setup do
    prev = Application.get_env(:ops_center, :topology)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :topology, prev),
        else: Application.delete_env(:ops_center, :topology)
    end)

    :ok
  end

  test "the default plan: mesh 10.80.N.1, bridge 172.20.N.0/24" do
    Application.delete_env(:ops_center, :topology)

    assert Topology.index("server3") == 3
    assert Topology.wireguard_ip("server3") == "10.80.3.1"
    assert Topology.fc_bridge_ip("server3") == "172.20.3.1"
    assert Topology.build_agent_host_ip("server1") == "172.20.1.11"
    assert Topology.ops_center_vm_ip("server2") == "172.20.2.12"
    assert Topology.fusebox_node("server1") == :"fusebox@10.80.1.1"
  end

  @tag :tmp_dir
  test "a deployment config file's :topology is applied early", %{tmp_dir: dir} do
    Application.delete_env(:ops_center, :topology)
    path = Path.join(dir, "extra.exs")

    File.write!(path, """
    import Config
    config :ops_center, :topology, wireguard_prefix: "10.66", bridge_octet_offset: 40
    config :ops_center, :unrelated, true
    """)

    assert :ok = Topology.apply_config_file(path)
    assert Topology.wireguard_ip("server2") == "10.66.2.1"
    assert Topology.fc_bridge_ip("server2") == "172.20.42.1"
  end

  test "a missing or empty deployment config file changes nothing" do
    Application.put_env(:ops_center, :topology, wireguard_prefix: "10.9")
    assert :ok = Topology.apply_config_file(nil)
    assert Topology.wireguard_ip("server1") == "10.9.1.1"
  end

  test "a fleet named alpha/beta/voter with custom CIDRs resolves end to end" do
    Application.put_env(:ops_center, :topology,
      server_indexes: %{"alpha" => 1, "beta" => 2, "voter" => 3},
      wireguard_prefix: "10.77",
      bridge_prefix: "10.1",
      bridge_octet_offset: 0,
      build_agent_host_octet: 21,
      ops_center_host_octet: 22,
      fusebox_node_prefix: "hostd",
      cluster_octet_blocks: %{1 => {60, 50}, 2 => {110, 50}}
    )

    assert Topology.known?("alpha")
    assert Topology.index("voter") == 3
    refute Topology.known?("gamma")
    assert Topology.wireguard_ip("beta") == "10.77.2.1"
    assert Topology.fc_bridge_ip("alpha") == "10.1.1.1"
    assert Topology.fc_bridge_subnet("voter") == "10.1.3.0"
    assert Topology.build_agent_host_ip("alpha") == "10.1.1.21"
    assert Topology.ops_center_vm_ip("beta") == "10.1.2.22"
    assert Topology.fusebox_node("alpha") == :"hostd@10.77.1.1"
    assert Topology.cluster_host_octet("beta", String.duplicate("a", 32)) in 110..159
    assert Topology.cluster_host_octet("voter", String.duplicate("a", 32)) == nil
  end

  test "a custom server name prefix replaces serverN parsing" do
    Application.put_env(:ops_center, :topology, server_name_prefix: "node")

    assert Topology.index("node4") == 4
    assert Topology.index("server4") == nil
  end

  test "reverse lookups follow the configured plan" do
    Application.put_env(:ops_center, :topology,
      server_indexes: %{"alpha" => 1, "beta" => 2},
      wireguard_prefix: "10.77",
      bridge_prefix: "10.1",
      bridge_octet_offset: 0,
      default_server: "alpha"
    )

    assert Topology.default_server() == "alpha"
    assert Topology.server_for_ip("10.77.2.1") == "beta"
    assert Topology.server_for_ip("10.1.1.37") == "alpha"
    assert Topology.server_for_ip("203.0.113.5") == nil
    assert Topology.mgmt_ip_for_bridge_gateway("10.1.2.1") == "10.77.2.1"
    assert Topology.mgmt_ip_for_bridge_gateway("10.1.2.9") == "10.1.2.9"
  end

  test "default plan reverse lookups" do
    Application.delete_env(:ops_center, :topology)

    assert Topology.default_server() == "server1"
    assert Topology.server_for_ip("10.80.3.1") == "server3"
    assert Topology.server_for_ip("10.80.3.10") == nil
    assert Topology.server_for_ip("172.20.2.40") == "server2"
    assert Topology.mgmt_ip_for_bridge_gateway("172.20.4.1") == "10.80.4.1"
  end
end

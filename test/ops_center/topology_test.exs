defmodule OpsCenter.TopologyTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Topology

  describe "index/1" do
    test "parses canonical serverN names" do
      assert Topology.index("server1") == 1
      assert Topology.index("server2") == 2
      assert Topology.index("server4") == 4
      assert Topology.index("server5") == 5
      assert Topology.index("server17") == 17
    end

    test "returns nil for non-serverN identities" do
      # test-factory names use a dash, OS hostnames / unknowns don't match
      assert Topology.index("server-1") == nil
      assert Topology.index("opscenter1") == nil
      assert Topology.index("ghost-server") == nil
      assert Topology.index("server") == nil
      assert Topology.index("server0") == nil
      assert Topology.index("serverX") == nil
    end
  end

  describe "known?/1" do
    test "true only for resolvable serverN names" do
      assert Topology.known?("server4")
      refute Topology.known?("server-4")
      refute Topology.known?("ghost-server")
    end
  end

  describe "per-server IP derivation" do
    test "matches the live server1/server2 values byte-for-byte" do
      assert Topology.wireguard_ip("server1") == "10.80.1.1"
      assert Topology.wireguard_ip("server2") == "10.80.2.1"

      assert Topology.fusebox_mgmt_ip("server1") == "10.80.1.1"
      assert Topology.fusebox_node("server1") == :"fusebox@10.80.1.1"
      assert Topology.fusebox_node("server2") == :"fusebox@10.80.2.1"

      assert Topology.fc_bridge_ip("server1") == "172.20.1.1"
      assert Topology.fc_bridge_ip("server2") == "172.20.2.1"
      assert Topology.pgbouncer_ip("server1") == "172.20.1.1"
      assert Topology.pgbouncer_ip("server2") == "172.20.2.1"

      assert Topology.build_agent_host_ip("server1") == "172.20.1.11"
      assert Topology.ops_center_vm_ip("server1") == "172.20.1.12"
      assert Topology.ops_center_vm_ip("server2") == "172.20.2.12"
    end

    test "derives the new server4/server5 boxes from the same formula" do
      assert Topology.wireguard_ip("server4") == "10.80.4.1"
      assert Topology.wireguard_ip("server5") == "10.80.5.1"

      assert Topology.fusebox_node("server4") == :"fusebox@10.80.4.1"
      assert Topology.fusebox_node("server5") == :"fusebox@10.80.5.1"

      assert Topology.fc_bridge_ip("server4") == "172.20.4.1"
      assert Topology.fc_bridge_ip("server5") == "172.20.5.1"
      assert Topology.pgbouncer_ip("server4") == "172.20.4.1"

      assert Topology.ops_center_vm_ip("server4") == "172.20.4.12"
      assert Topology.ops_center_vm_ip("server5") == "172.20.5.12"
    end

    test "honours a custom fusebox node prefix (test EPMD isolation)" do
      assert Topology.fusebox_node("server1", "fusebox_test") == :"fusebox_test@10.80.1.1"
    end

    test "returns nil for unknown servers instead of a bogus IP" do
      assert Topology.wireguard_ip("ghost-server") == nil
      assert Topology.fusebox_node("ghost-server") == nil
      assert Topology.fc_bridge_ip("ghost-server") == nil
      assert Topology.ops_center_vm_ip("ghost-server") == nil
    end
  end

  describe "project_cluster_ip/3 + cluster_host_octet/2 (B-178 single writer)" do
    # NOTE the production semantics (inherited verbatim from both pre-B-178
    # derivations): the "byte" is the raw 31st CHARACTER of the 64-char hex
    # string (ASCII 48..57 / 97..102), not a decoded hash byte.
    @hash String.duplicate("a", 30) <> "5" <> String.duplicate("a", 33)

    test "server1/server2 octets are BYTE-IDENTICAL to the pre-B-178 formula" do
      # Old formula (both former derivations agreed here): index*50 + 10 + rem(byte, 50).
      # Live VMs on server1/2 hold these addresses — a change here churns
      # desired_config_hash fleet-wide on deploy. Frozen.
      <<_::binary-size(30), byte::8, _::binary>> = @hash

      assert Topology.cluster_host_octet("server1", @hash) == 1 * 50 + 10 + rem(byte, 50)
      assert Topology.cluster_host_octet("server2", @hash) == 2 * 50 + 10 + rem(byte, 50)
      assert Topology.project_cluster_ip(1, "server1", @hash) == "10.10.1.#{60 + rem(byte, 50)}"
    end

    test "server4/server5 blocks are disjoint from the legacy pair and never overflow" do
      for ch <- ~c"0123456789abcdef" do
        hash = String.duplicate("a", 30) <> <<ch>> <> String.duplicate("a", 33)
        o1 = Topology.cluster_host_octet("server1", hash)
        o2 = Topology.cluster_host_octet("server2", hash)
        o4 = Topology.cluster_host_octet("server4", hash)
        o5 = Topology.cluster_host_octet("server5", hash)
        assert o1 in 60..109
        assert o2 in 110..159
        assert o4 in 160..204
        assert o5 in 205..249
      end
    end

    test "no-hash form keeps the legacy octet=serverN behaviour" do
      assert Topology.project_cluster_ip(1, "server4", nil) == "10.10.1.4"
    end

    test "nil network_id and unknown servers fail closed" do
      assert Topology.project_cluster_ip(nil, "server1", @hash) == nil
      assert Topology.project_cluster_ip(1, "ghost-server", @hash) == nil
      assert Topology.cluster_host_octet("server3", @hash) == nil
    end
  end
end

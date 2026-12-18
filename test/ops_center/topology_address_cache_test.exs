defmodule OpsCenter.TopologyAddressCacheTest do
  @moduledoc """
  B-4868: per-server addresses come from the servers table. A cache file
  written from the table feeds the boot dial path (config/runtime.exs runs
  before the Repo exists); the name-derived plan is only the fallback.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Factory
  alias OpsCenter.Topology
  alias OpsCenter.Topology.AddressCache

  setup do
    prev = Application.get_env(:ops_center, :topology)
    on_exit(fn -> Application.put_env(:ops_center, :topology, prev || []) end)

    path = Path.join(System.tmp_dir!(), "topo-cache-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    %{path: path}
  end

  test "a table address wins over the derived plan; unknown names still derive" do
    Topology.put_server_addresses(%{"server3" => "10.9.9.3"})
    assert Topology.wireguard_ip("server3") == "10.9.9.3"
    assert Topology.fusebox_node("server3") == :"fusebox@10.9.9.3"
    assert Topology.wireguard_ip("server2") == "10.80.2.1"
    assert Topology.server_for_ip("10.9.9.3") == "server3"
  end

  test "refresh reads the servers table and writes the boot cache", %{path: path} do
    Factory.create!(:server, %{name: "server6", wireguard_ip: "10.66.0.6"})
    Factory.create!(:server, %{name: "server8", wireguard_ip: "not-an-ip"})

    assert {:ok, addrs} = AddressCache.refresh(path)
    assert addrs["server6"] == "10.66.0.6"
    refute Map.has_key?(addrs, "server8")
    assert Topology.wireguard_ip("server6") == "10.66.0.6"

    Application.put_env(:ops_center, :topology, [])
    assert :ok = Topology.apply_address_cache(path)
    assert Topology.wireguard_ip("server6") == "10.66.0.6"
  end

  test "a missing or corrupt cache file is ignored at boot", %{path: path} do
    assert :ok = Topology.apply_address_cache(nil)
    assert :ok = Topology.apply_address_cache(path)
    File.write!(path, "{not json")
    assert :ok = Topology.apply_address_cache(path)
    assert Topology.wireguard_ip("server2") == "10.80.2.1"
  end

  test "cache entries must be valid IP addresses", %{path: path} do
    File.write!(path, Jason.encode!(%{"server4" => "10.4.4.4", "server5" => "$(evil)"}))
    assert :ok = Topology.apply_address_cache(path)
    assert Topology.wireguard_ip("server4") == "10.4.4.4"
    assert Topology.wireguard_ip("server5") == "10.80.5.1"
  end
end

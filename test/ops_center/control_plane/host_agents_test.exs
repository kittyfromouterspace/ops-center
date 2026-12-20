defmodule OpsCenter.ControlPlane.HostAgentsTest do
  use OpsCenter.DataCase, async: true

  import ExUnit.CaptureIO

  alias OpsCenter.ControlPlane.HostAgents
  alias OpsCenter.Release.Bootstrap

  setup do
    capture_io(fn ->
      {:ok, _} = Bootstrap.register_server("server2", ip_address: "192.0.2.12")
      {:ok, _} = Bootstrap.register_server("server1", ip_address: "192.0.2.11")
      {:ok, _} = Bootstrap.register_server("voter", ip_address: "192.0.2.13", host_type: :vm)
    end)

    :ok
  end

  defp node_for("server1"), do: :"fusebox@10.80.1.1"
  defp node_for("server2"), do: :"fusebox@10.80.2.1"

  defp probe(:"fusebox@10.80.1.1"), do: {:ok, %{version: "1.1.3", uptime_s: 3600}}
  defp probe(_), do: :down

  test "one row per server that runs a host agent, in name order" do
    rows = HostAgents.status(node_for: &node_for/1, probe: &probe/1, expected: "v1.1.3")

    assert [
             %{
               server: "server1",
               connected: true,
               version: "1.1.3",
               uptime_s: 3600,
               current: true
             },
             %{server: "server2", connected: false, version: nil, current: nil}
           ] = rows
  end

  test "a version that is not the pinned release is flagged" do
    [row | _] = HostAgents.status(node_for: &node_for/1, probe: &probe/1, expected: "v1.1.4")
    assert row.current == false
  end

  test "no verdict without a release tag to compare against" do
    [row | _] = HostAgents.status(node_for: &node_for/1, probe: &probe/1, expected: "main")
    assert row.current == nil
  end

  test "a host whose agent does not answer in time is reported, not waited on" do
    slow = fn _ -> Process.sleep(5_000) end

    {us, rows} =
      :timer.tc(fn -> HostAgents.status(node_for: &node_for/1, probe: slow, timeout: 200) end)

    assert us < 2_000_000
    assert Enum.all?(rows, &(&1.connected == false))
  end
end

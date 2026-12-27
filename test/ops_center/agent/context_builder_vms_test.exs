defmodule OpsCenter.Agent.ContextBuilderVmsTest do
  @moduledoc "B-73: the ops agent is told about the VMs that really run."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.ContextBuilder
  alias OpsCenter.Factory

  test "the VMs section names the running VMs and counts the ones that are down" do
    project = Factory.create!(:project)
    server = Factory.create!(:server, %{name: "ctx-srv-1"})
    Factory.heartbeat!(project, server, %{vm_name: "ctx-up", observed_ip: "172.20.1.9"})
    Factory.heartbeat!(Factory.create!(:project), server, %{vm_name: "ctx-down", health: :down})

    state = ContextBuilder.build_system_state()

    assert state =~ "### VMs (1 running, 1 down)"
    assert state =~ "- ctx-up on ctx-srv-1: ok (172.20.1.9)"
    assert state =~ "- ctx-down on ctx-srv-1: down"
  end
end

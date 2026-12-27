defmodule OpsCenter.Fleet.LiveVmsTest do
  @moduledoc "B-73: the VMs of the fleet come from heartbeats (replica_states)."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Factory
  alias OpsCenter.Fleet.LiveVms

  # `system` is not accepted by :create; only a release bootstrap sets it.
  defp system_project!(slug),
    do: :project |> Factory.create!(%{slug: slug}) |> Ash.Seed.update!(%{system: true})

  defp names({:ok, vms}), do: Enum.map(vms, & &1.name)

  test "lists a heartbeating VM with its mission and server" do
    project = Factory.create!(:project, %{name: "Shop", slug: "shop"})
    server = Factory.create!(:server, %{name: "vm-srv-1"})

    Factory.heartbeat!(project, server, %{
      vm_name: "shop-0a1b2c3d4e5f",
      observed_ip: "172.20.1.30",
      observed_version: String.duplicate("a", 64)
    })

    assert {:ok, [vm]} = LiveVms.list(authorize?: false)

    assert %{
             name: "shop-0a1b2c3d4e5f",
             mission: "Shop",
             mission_slug: "shop",
             server: "vm-srv-1",
             ip: "172.20.1.30",
             health: :ok,
             version: "aaaaaaaaaaaa"
           } = vm

    assert vm.server_id == server.id
    assert %DateTime{} = vm.last_heartbeat_at
  end

  test "keeps a VM that is down, sorted by server and name" do
    project = Factory.create!(:project)
    other = Factory.create!(:project)
    one = Factory.create!(:server, %{name: "vm-srv-a"})
    two = Factory.create!(:server, %{name: "vm-srv-b"})

    Factory.heartbeat!(project, two, %{vm_name: "alpha-2"})
    Factory.heartbeat!(project, one, %{vm_name: "beta-1", health: :down})
    Factory.heartbeat!(other, one, %{vm_name: "alpha-1"})

    assert names(LiveVms.list(authorize?: false)) == ["alpha-1", "beta-1", "alpha-2"]
  end

  test "leaves out the host agent and a replica that has no VM yet" do
    server = Factory.create!(:server)
    agent = system_project!("fusebox")

    Factory.heartbeat!(agent, server, %{vm_name: "fusebox@10.80.1.1"})
    Factory.heartbeat!(Factory.create!(:project), server, %{vm_name: nil})

    assert LiveVms.list(authorize?: false) == {:ok, []}
  end

  test "filters by server" do
    project = Factory.create!(:project)
    one = Factory.create!(:server)
    two = Factory.create!(:server)
    Factory.heartbeat!(project, one, %{vm_name: "here-1"})
    Factory.heartbeat!(project, two, %{vm_name: "there-1"})

    assert names(LiveVms.list(server_id: one.id, authorize?: false)) == ["here-1"]
  end

  describe "as a fleet operator who is not an admin" do
    setup do
      previous = Application.get_env(:ops_center, :user_role_scope)
      Application.put_env(:ops_center, :user_role_scope, :fleet)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:ops_center, :user_role_scope, previous),
          else: Application.delete_env(:ops_center, :user_role_scope)
      end)
    end

    test "system missions' VMs are left out" do
      server = Factory.create!(:server)
      Factory.heartbeat!(Factory.create!(:project), server, %{vm_name: "tenant-1"})

      system = system_project!("sys-b73")
      Factory.heartbeat!(system, server, %{vm_name: "system-1"})

      user = Factory.create!(:user, %{platform_role: :user})
      admin = Factory.create!(:user, %{platform_role: :admin})

      assert names(LiveVms.list(actor: user)) == ["tenant-1"]
      assert names(LiveVms.list(actor: admin)) == ["system-1", "tenant-1"]
    end
  end
end

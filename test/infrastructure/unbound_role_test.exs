defmodule OpsCenter.Infrastructure.UnboundRoleTest do
  @moduledoc """
  B-5119: static checks on the per-host guest resolver (unbound role) and its
  wiring into the playbooks.
  """
  use ExUnit.Case, async: true

  @role Path.expand("../../infrastructure/roles/unbound", __DIR__)
  @conf Path.join(@role, "templates/unbound.conf.j2")
  @defaults Path.join(@role, "defaults/main.yml")
  @tasks Path.join(@role, "tasks/main.yml")
  @nftables_tasks Path.expand("../../infrastructure/roles/nftables/tasks/main.yml", __DIR__)
  @site Path.expand("../../infrastructure/playbooks/site.yml", __DIR__)
  @bringup Path.expand("../../infrastructure/playbooks/bringup-new-server-vm.yml", __DIR__)

  defp conf, do: File.read!(@conf)

  # Edge hosts: the resolver must only ever answer the bridge and loopback.
  test "listens on the bridge gateway and loopback only" do
    interfaces = Regex.scan(~r/^\s*interface:\s*(.+)$/m, conf(), capture: :all_but_first)

    assert List.flatten(interfaces) == ["{{ fc_bridge_ip }}", "127.0.0.1"]
    refute conf() =~ "0.0.0.0/0"

    access = Regex.scan(~r/^\s*access-control:\s*(.+)$/m, conf(), capture: :all_but_first)

    assert List.flatten(access) == ["127.0.0.0/8 allow", "{{ fc_bridge_subnet }} allow"]
  end

  test ".internal is answered here: listed names, everything else NXDOMAIN" do
    assert conf() =~ ~s(local-zone: "internal." static)
    assert conf() =~ "unbound_internal_hosts"
  end

  # The host agent keeps project names current through unbound-control; the
  # control channel must be a local Unix socket, never a TCP port.
  test "remote control is a local Unix socket" do
    assert conf() =~ ~r/^remote-control:\n\s+control-enable: yes$/m
    assert conf() =~ ~r/^\s+control-interface: \{\{ unbound_control_socket \}\}$/m
    assert "/" <> _ = YamlElixir.read_from_file!(@defaults)["unbound_control_socket"]
  end

  test "an upstream flap degrades to stale answers" do
    assert conf() =~ ~r/^\s*serve-expired: yes$/m
  end

  test "forwarding is optional: no installation's upstreams baked into the defaults" do
    defaults = YamlElixir.read_from_file!(@defaults)
    assert defaults["unbound_forwarders"] == []
    assert defaults["unbound_internal_hosts"] == %{}
    assert conf() =~ "{% if unbound_forwarders | length > 0 %}"
  end

  test "the rendered config is checked before unbound takes over port 53" do
    names = @tasks |> YamlElixir.read_from_file!() |> Enum.map(& &1["name"])

    check = Enum.find_index(names, &(&1 =~ "Validate the rendered unbound config"))
    retire = Enum.find_index(names, &(&1 =~ "Retire the systemd-resolved bridge stub"))
    start = Enum.find_index(names, &(&1 =~ "Enable and start unbound"))

    assert check && retire && start
    assert check < retire and retire < start
  end

  test "the nftables role no longer runs the old resolved stub listener" do
    tasks = File.read!(@nftables_tasks)
    refute tasks =~ "DNSStubListenerExtra"
    refute tasks =~ "fc-bridge-resolved-rebind.service\n"
  end

  test "site.yml applies the role to every Firecracker host after the bridge exists" do
    plays = YamlElixir.read_from_file!(@site)
    names = Enum.map(plays, & &1["name"])

    unbound = Enum.find_index(plays, &("unbound" in roles(&1)))
    firecracker = Enum.find_index(names, &(&1 == "Setup Firecracker + Podman"))

    assert unbound, "no play applies the unbound role"
    assert Enum.at(plays, unbound)["hosts"] == "firecracker_hosts"
    assert unbound > firecracker
  end

  test "a new host gets the resolver at bringup" do
    assert File.read!(@bringup) =~ ~r/include_role:\s*\n\s*name: unbound/
  end

  defp roles(play) do
    play
    |> Map.get("roles", [])
    |> Enum.map(fn
      %{"role" => role} -> role
      role -> role
    end)
  end

  # B-5131: in --check, apt only simulates the install, so on a fresh host
  # the unbound unit does not exist and every systemd task on it fails.
  describe "check mode on a host without unbound" do
    @handlers Path.join(@role, "handlers/main.yml")
    @guard "not (unbound_install_simulated | default(false))"

    defp tasks, do: YamlElixir.read_from_file!(@tasks)
    defp task(name), do: Enum.find(tasks(), &(&1["name"] =~ name)) || flunk("no task #{name}")
    defp whens(task), do: List.wrap(task["when"])

    test "the install is registered and the simulated install is named" do
      assert task("Install unbound")["register"] == "unbound_pkg"

      fact = task("Note whether the install is only simulated")
      assert fact["ansible.builtin.set_fact"]["unbound_install_simulated"] =~ "ansible_check_mode"

      assert fact["ansible.builtin.set_fact"]["unbound_install_simulated"] =~
               "unbound_pkg is changed"
    end

    test "systemd tasks on unbound are skipped while the install is only simulated" do
      assert @guard in whens(task("Enable and start unbound"))

      [handler] = YamlElixir.read_from_file!(@handlers)
      assert @guard in whens(handler)
    end

    test "check mode says what a real run would do instead" do
      notice = task("Check mode: unbound is not installed yet")
      assert notice["ansible.builtin.debug"]
      assert "unbound_install_simulated | default(false)" in whens(notice)
    end

    test "the read-only config probe reports the real state in check mode" do
      assert task("Check whether our unbound config is already in place")["check_mode"] == false
    end
  end
end

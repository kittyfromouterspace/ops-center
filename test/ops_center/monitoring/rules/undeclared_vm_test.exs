defmodule OpsCenter.Monitoring.Rules.UndeclaredVmTest do
  @moduledoc """
  B-826 — default-deny for VMs.

  The load-bearing property is that the STEADY STATE IS CLEAN. A hygiene rule
  that is permanently amber trains people to ignore hygiene rules, which is the
  failure `be_build_agent` has been demonstrating for weeks (B-819). So most of
  these tests are about what must NOT produce a finding.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.UndeclaredVm

  defp vm(name, server, registered \\ false) do
    %{
      "vm_name" => name,
      "server" => server,
      "registered" => registered,
      "heartbeating" => registered,
      "image" => "/var/lib/firecracker/images/#{name}.ext4",
      "ip" => "172.20.4.13",
      "pid" => 1234
    }
  end

  defp service(name, hosts, kind \\ :pinned_vm, enabled \\ true) do
    %{name: name, hosts: hosts, kind: kind, enabled: enabled}
  end

  describe "the steady state is clean" do
    test "a project-registered VM is never reported" do
      vms = [vm("example-app-aa709c52d6d9", "server4", true)]
      assert UndeclaredVm.findings_for(vms, []) == []
    end

    test "the live fleet as measured 2026-07-30 produces ZERO findings" do
      # 18 running VMs, the only two unregistered being chat-vm on server4/5 —
      # which B-825 declares. If this ever starts failing, either a VM appeared
      # that nobody declared (the point of the rule) or B-825's row was lost.
      vms = [
        vm("example-app-aa709c52d6d9", "server4", true),
        vm("ops-center-d7359661e2b1", "server4", true),
        vm("blog-7d922fb385cd", "server4", true),
        vm("build-agent-93de62b873f6", "server4", true),
        vm("chat-vm", "server4"),
        vm("chat-vm", "server5"),
        vm("example-app-parse-aa709c52d6d9", "server7", true)
      ]

      services = [service("chat-vm", ["server4", "server5"])]

      assert UndeclaredVm.findings_for(vms, services) == []
    end
  end

  describe "what it catches" do
    test "an undeclared VM on a fleet host is reported at :info" do
      [f] = UndeclaredVm.findings_for([vm("mystery-box", "server6")], [])

      assert f.severity == :info, "hygiene signal, not a page"
      assert f.scope_key == "mystery-box/server6"
      assert f.message =~ "Undeclared VM mystery-box"
      assert f.metadata["server"] == "server6"
    end

    test "chat-vm BEFORE B-825 declared it — the case this rule exists for" do
      # running_vms returned exactly this for weeks (B-590) and nothing fired;
      # four days later chat-vm was down on both hosts with no alert.
      findings =
        UndeclaredVm.findings_for([vm("chat-vm", "server4"), vm("chat-vm", "server5")], [])

      assert length(findings) == 2

      assert findings |> Enum.map(& &1.scope_key) |> Enum.sort() == [
               "chat-vm/server4",
               "chat-vm/server5"
             ]
    end

    test "a declared VM on the WRONG host is still drift" do
      # chat-vm belongs on server4/5. On server6 it is unaccounted for, and that
      # is worth knowing — a declaration is per-host, not a global pass.
      services = [service("chat-vm", ["server4", "server5"])]

      [f] = UndeclaredVm.findings_for([vm("chat-vm", "server6")], services)
      assert f.scope_key == "chat-vm/server6"
    end
  end

  describe "what counts as declared" do
    test "a PARKED (enabled: false) row still counts as declared" do
      # Parking says "do not check liveness", not "pretend this is unknown".
      # Treating it as undeclared would make parking a row produce a NEW alert,
      # which is the opposite of what an operator asked for.
      services = [service("chat-vm", ["server4"], :pinned_vm, false)]
      assert UndeclaredVm.findings_for([vm("chat-vm", "server4")], services) == []
    end

    test "an :ignored row silences it — the declared escape hatch" do
      services = [service("debug-box", ["server6"], :ignored)]
      assert UndeclaredVm.findings_for([vm("debug-box", "server6")], services) == []
    end

    test "an :ignored row with empty hosts means anywhere" do
      services = [service("debug-box", [], :ignored)]

      assert UndeclaredVm.findings_for(
               [vm("debug-box", "server4"), vm("debug-box", "server7")],
               services
             ) == []
    end

    test "a row for a DIFFERENT name does not silence anything" do
      services = [service("chat-vm", ["server4"], :ignored)]
      [f] = UndeclaredVm.findings_for([vm("something-else", "server4")], services)
      assert f.scope_key == "something-else/server4"
    end
  end

  describe "fails silent, not loud" do
    test ":unavailable produces NO findings" do
      # An RPC timeout must not render as "the whole fleet is undeclared". A
      # fleet-wide storm from one failed scan is worse than the gap this closes.
      assert UndeclaredVm.findings_for(:unavailable, []) == []
    end

    test "a garbage observation produces no findings rather than crashing" do
      assert UndeclaredVm.findings_for(nil, []) == []
    end

    test "an empty fleet produces no findings" do
      assert UndeclaredVm.findings_for([], []) == []
    end
  end

  describe "a VM still being created" do
    test "a nameless VM is not reported (fusebox has not named it yet)" do
      assert UndeclaredVm.findings_for([vm("", "server7"), vm(nil, "server4")], []) == []
    end
  end
end

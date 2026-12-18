defmodule OpsCenter.Maintenance.UnitRestartCampaignTest do
  @moduledoc "B-1816: the restart_units rung, raised one unit at a time."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Maintenance.UnitRestartCampaign

  require Ash.Query

  setup do
    prev = %{
      campaign: Application.get_env(:ops_center, :unit_restart_campaign),
      auto: Application.get_env(:ops_center, :agent_auto_approve)
    }

    Application.put_env(:ops_center, :agent_auto_approve,
      mode: :shadow,
      tools: [],
      unit_restart: false
    )

    Application.put_env(:ops_center, :unit_restart_campaign, mode: :propose)

    on_exit(fn ->
      Application.put_env(:ops_center, :unit_restart_campaign, prev.campaign || [])
      Application.put_env(:ops_center, :agent_auto_approve, prev.auto || [])
      Application.delete_env(:ops_center, :maintenance_fusebox_rpc_override)
      Application.delete_env(:ops_center, :maintenance_observe_override)
    end)

    :ok
  end

  # server4 on 2026-10-08: kernel current, two tunnel units owed a restart.
  defp host(units) do
    %{
      server: "server4",
      status: :online,
      class: "compute",
      collected_at: DateTime.utc_now(),
      kernel_stale: false,
      reboot_required: false,
      updates: %{
        "kernel_running" => "7.0.0-38-generic",
        "kernel_installed" => "7.0.0-38-generic",
        "services_need_restart" => units,
        "package_scan_age_s" => 100
      },
      sole_replica_projects: [],
      builds_in_flight: 0,
      runs_patroni: false
    }
  end

  defp stub(units, advertised) do
    fleet = %{
      now: DateTime.utc_now(),
      patroni: %{reachable: true, divergent: false, members: []},
      peers: []
    }

    Application.put_env(:ops_center, :maintenance_observe_override, fn ->
      {[host(units)], fleet}
    end)

    test_pid = self()

    Application.put_env(:ops_center, :maintenance_fusebox_rpc_override, fn _node, mod, fun, _args, _t ->
      send(test_pid, {:rpc, mod, fun})

      case {mod, fun} do
        {Fusebox.Systemd, :allowed_services} -> advertised
        other -> raise "unexpected rpc #{inspect(other)}"
      end
    end)
  end

  defp props do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == "restart_host_unit")
    |> Ash.read!(authorize?: false)
  end

  test "off by default" do
    Application.put_env(:ops_center, :unit_restart_campaign, [])
    assert UnitRestartCampaign.tick(DateTime.utc_now()) == :off
  end

  test "an owed, advertised unit becomes ONE guarded restart_host_unit proposal" do
    stub(
      ["site-a-tunnel.service", "site-b-tunnel.service"],
      ["haproxy", "site-a-tunnel", "site-b-tunnel"]
    )

    assert {:proposed, "server4", "site-a-tunnel.service", id, nil} =
             UnitRestartCampaign.tick(DateTime.utc_now())

    {:ok, p} = AgentActionProposal.get(id, authorize?: false)
    assert p.status == :awaiting_approval
    assert p.tool_args == %{"server" => "server4", "unit" => "site-a-tunnel.service"}

    # The next tick waits on that card; it does not stack a second unit.
    assert {:awaiting_approval, "site-a-tunnel.service@server4", ^id} =
             UnitRestartCampaign.tick(DateTime.utc_now())

    assert length(props()) == 1
  end

  test "B-2456: with unit_restart graduation on, the campaign's proposal is born approved by policy" do
    Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])
    stub(["site-a-tunnel.service"], ["site-a-tunnel"])

    assert {:proposed, "server4", "site-a-tunnel.service", id, nil} =
             UnitRestartCampaign.tick(DateTime.utc_now())

    {:ok, p} = AgentActionProposal.get(id, authorize?: false)
    assert p.status == :approved
    assert p.approved_by_email == OpsCenter.Agent.AutoApprove.approver()
  end

  test "an open restart card from another author holds the campaign (no duplicate cards)" do
    stub(["site-a-tunnel.service"], ["site-a-tunnel"])

    {:ok, other} =
      OpsCenter.Agent.Proposals.author(
        %{
          trigger_type: "alert",
          trigger_id: "dafbae01:site-a-tunnel.service",
          scope_key: "host:server4",
          proposed_action: "restart",
          diagnosis: "raised by the SRE agent",
          tool_name: "restart_host_unit",
          tool_args: %{"server" => "server4", "unit" => "site-a-tunnel.service"},
          memory_refs: []
        },
        nil
      )

    assert {:awaiting_approval, "site-a-tunnel.service@server4", id} =
             UnitRestartCampaign.tick(DateTime.utc_now())

    assert id == other.id
    assert length(props()) == 1
  end

  test "units the host will not drive become a finding, not a futile proposal" do
    stub(["patroni.service"], ["haproxy", "fail2ban"])

    assert {:no_drivable_unit, "server4", ["patroni.service"], {:finding, number}} =
             UnitRestartCampaign.tick(DateTime.utc_now())

    assert props() == []

    # Deduped on the unit set: the next tick resolves to the same ticket.
    assert {:no_drivable_unit, "server4", _, {:finding, ^number}} =
             UnitRestartCampaign.tick(DateTime.utc_now())
  end

  test "nothing owed, nothing raised" do
    stub([], ["haproxy"])
    assert UnitRestartCampaign.tick(DateTime.utc_now()) == :nothing_owed
    refute_received {:rpc, _, _}
  end

  test "split_advertised/2 matches the dispatcher's .service-less names" do
    assert UnitRestartCampaign.split_advertised(
             ["fail2ban.service", "patroni.service", "podman"],
             ["fail2ban", "podman"]
           ) == {["fail2ban.service", "podman"], ["patroni.service"]}
  end

  test "B-2525: patroni stays undrivable even when the host advertises it" do
    # The PatroniMember converger's sudoers grant makes fusebox advertise
    # patroni; the campaign must still route it to the human-facing finding.
    assert UnitRestartCampaign.split_advertised(
             ["patroni.service", "fail2ban.service"],
             ["patroni", "fail2ban"]
           ) == {["fail2ban.service"], ["patroni.service"]}
  end
end

defmodule OpsCenter.Maintenance.RebootCampaignTest do
  @moduledoc "2026-10-03: rolling kernel reboots raised one host at a time."
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Maintenance.RebootCampaign

  require Ash.Query

  setup do
    use_noop_recollect_embedding()
    on_exit(&drain_recollect_tasks/0)

    prev = %{
      campaign: Application.get_env(:ops_center, :reboot_campaign),
      auto: Application.get_env(:ops_center, :agent_auto_approve)
    }

    Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])
    Application.put_env(:ops_center, :reboot_campaign, mode: :propose)

    on_exit(fn ->
      Application.put_env(:ops_center, :reboot_campaign, prev.campaign || [])
      Application.put_env(:ops_center, :agent_auto_approve, prev.auto || [])
      Application.delete_env(:ops_center, :maintenance_fusebox_rpc_override)
      Application.delete_env(:ops_center, :maintenance_observe_override)
    end)

    :ok
  end

  defp host(overrides \\ %{}) do
    Map.merge(
      %{
        server: "server6",
        status: :online,
        class: "build_hosts",
        collected_at: DateTime.utc_now(),
        kernel_stale: true,
        reboot_required: false,
        updates: %{
          "kernel_running" => "7.0.0-34-generic",
          "kernel_installed" => "7.0.0-38-generic",
          "services_need_restart" => [],
          "package_scan_age_s" => 100
        },
        sole_replica_projects: ["build_agent"],
        builds_in_flight: 0,
        runs_patroni: false
      },
      overrides
    )
  end

  defp stub(hosts, nft_answer) do
    fleet = %{
      now: DateTime.utc_now(),
      patroni: %{reachable: true, divergent: false, members: []},
      peers: []
    }

    Application.put_env(:ops_center, :maintenance_observe_override, fn -> {hosts, fleet} end)

    test_pid = self()

    Application.put_env(:ops_center, :maintenance_fusebox_rpc_override, fn _node, mod, fun, _args, _t ->
      send(test_pid, {:rpc, mod, fun})

      case {mod, fun} do
        {Fusebox.HostPrecheck, :nftables} -> nft_answer
        other -> raise "unexpected rpc #{inspect(other)}"
      end
    end)
  end

  defp campaign_props do
    AgentActionProposal
    |> Ash.Query.filter(trigger_type == "maintenance" and tool_name == "reboot_host")
    |> Ash.read!(authorize?: false)
  end

  test "off by default: nothing happens" do
    Application.put_env(:ops_center, :reboot_campaign, [])
    assert RebootCampaign.tick(DateTime.utc_now()) == :off
  end

  test "propose: a dry run executes, then ONE real reboot awaits approval with attested evidence" do
    stub([host()], {:ok, %{file: "/etc/nftables.conf"}})

    assert {:proposed, "server6", id, :awaiting_approval} =
             RebootCampaign.tick(DateTime.utc_now())

    assert_received {:rpc, Fusebox.HostPrecheck, :nftables}

    [dry] = Enum.filter(campaign_props(), &(&1.tool_args["dry_run"] == true))
    assert dry.status == :executed
    assert dry.outcome =~ "WOULD reboot"

    {:ok, real} = AgentActionProposal.get(id, authorize?: false)
    assert real.tool_args["server"] == "server6"
    assert real.tool_args["accept_downtime"] == ["build_agent"]
    assert real.tool_args["prerequisites_attested"] == true
    assert real.diagnosis =~ "nft -c -f /etc/nftables.conf"
    assert real.diagnosis =~ "build_agent"

    # The next tick waits for the human; nothing is duplicated.
    assert {:waiting_for_approval, "server6", ^id} = RebootCampaign.tick(DateTime.utc_now())
    assert length(campaign_props()) == 2
  end

  test "a host that cannot be checked is skipped, not a wall (server3 has no fusebox)" do
    hosts = [
      host(%{server: "server3", class: "db_voters", sole_replica_projects: []}),
      host(%{server: "server7", sole_replica_projects: []})
    ]

    fleet = %{
      now: DateTime.utc_now(),
      patroni: %{reachable: true, divergent: false, members: []},
      peers: []
    }

    Application.put_env(:ops_center, :maintenance_observe_override, fn -> {hosts, fleet} end)

    # Plan order puts server3 first; its check fails as it does in prod
    # (no fusebox there), every later host passes.
    calls = :counters.new(1, [])

    Application.put_env(:ops_center, :maintenance_fusebox_rpc_override, fn _node, Fusebox.HostPrecheck, :nftables, _, _ ->
      :counters.add(calls, 1, 1)

      if :counters.get(calls, 1) == 1,
        do: {:error, "Fusebox RPC failed: :nodedown"},
        else: {:ok, %{}}
    end)

    result = RebootCampaign.tick(DateTime.utc_now())
    assert {:proposed, server, _id, :awaiting_approval, {:skipped, skipped}} = result
    assert server == "server7"
    assert [{"server3", {:nftables_not_attested, _}}] = skipped
  end

  test "a ruleset that would not load proposes nothing" do
    stub([host()], {:error, {:nft_check_failed, 1, "Error: syntax"}})

    assert {:none_started, [{"server6", {:nftables_not_attested, _}}]} =
             RebootCampaign.tick(DateTime.utc_now())

    assert campaign_props() == []
  end

  test "an active config-drift alert on the host proposes nothing" do
    stub([host()], {:ok, %{file: "/etc/nftables.conf"}})

    Ash.Seed.seed!(Alert, %{
      service_name: "server6",
      alert_type: :host_config_drift,
      severity: :warning,
      status: :active,
      message: "nftables.conf drifted"
    })

    assert {:none_started, [{"server6", {:nftables_not_attested, {:config_drift, ["server6"]}}}]} =
             RebootCampaign.tick(DateTime.utc_now())

    refute_received {:rpc, Fusebox.HostPrecheck, :nftables}
  end

  test "an approved campaign reboot is dispatched on the next tick" do
    stub([host()], {:ok, %{file: "/etc/nftables.conf"}})
    {:proposed, _, id, _} = RebootCampaign.tick(DateTime.utc_now())

    {:ok, real} = AgentActionProposal.get(id, authorize?: false)
    {:ok, _} = real |> Proposals.approve("go", nil) |> then(fn _ -> approve!(real) end)

    # REBOOT_RUNG_MODE is dry_run_only in tests: the dispatch is attempted and refused.
    assert {:dispatched, "server6", ^id, _} = RebootCampaign.tick(DateTime.utc_now())
    {:ok, after_} = AgentActionProposal.get(id, authorize?: false)
    assert after_.status == :failed
    assert after_.outcome =~ "reboot_actuation_disabled"
  end

  defp approve!(proposal) do
    admin = OpsCenter.Factory.create!(:admin)
    AgentActionProposal.approve(proposal, "approved in test", actor: admin)
  end

  test "a leader host it will not raise files ONE finding naming the switchover (B-1817)" do
    # 2026-10-01..09: server5 held the leader; the skip lived only in a log line.
    hosts = [
      host(%{server: "server5", class: "compute", sole_replica_projects: [], runs_patroni: true})
    ]

    fleet = %{
      now: DateTime.utc_now(),
      patroni: %{
        reachable: true,
        divergent: false,
        members: [
          %{"member" => "server5", "leader" => true, "state" => "running", "lag" => nil},
          %{"member" => "server4", "leader" => false, "state" => "streaming", "lag" => 0}
        ]
      },
      peers: []
    }

    Application.put_env(:ops_center, :maintenance_observe_override, fn -> {hosts, fleet} end)

    assert {:leader_needs_switchover, "server5", {:finding, number}} =
             RebootCampaign.tick(DateTime.utc_now())

    assert {:leader_needs_switchover, "server5", {:finding, ^number}} =
             RebootCampaign.tick(DateTime.utc_now())

    item =
      number
      |> OpsCenter.Planning.BacklogItem.by_number!(authorize?: false)
      |> List.wrap()
      |> hd()

    assert item.title =~ "waiting on a human for server5: patroni_switchover"
    assert item.body =~ "switchover --leader server5 --candidate server4"
    assert item.body =~ "raises the dry run and the reboot proposal for server5"
    assert campaign_props() == []
  end

  test "human_finding/1 dedups per server and kernel, and leaves out the attestable step" do
    plan = %{
      "server" => "server5",
      "why" => "kernel stale",
      "pending" => %{"kernel_installed" => "7.0.0-38-generic"},
      "human_prerequisites" => [
        %{"action" => "apply_nftables_role", "command" => "ansible …", "why" => "w1"},
        %{"action" => "patroni_switchover", "command" => "patronictl switchover", "why" => "w2"}
      ]
    }

    f = RebootCampaign.human_finding(plan)
    assert f.trigger_id == "reboot-campaign/server5/7.0.0-38-generic/human-prerequisite"
    assert f.recommended_action =~ "`patronictl switchover`"
    refute f.recommended_action =~ "ansible"
  end

  describe "pick/1" do
    defp plan(server, prereqs),
      do: %{
        "server" => server,
        "steps" => [%{"action" => "reboot_host"}],
        "human_prerequisites" => Enum.map(prereqs, &%{"action" => &1})
      }

    test "the first host whose only prerequisite is the attestable nftables one" do
      assert {:ok, %{"server" => "server7"}} =
               RebootCampaign.pick(%{
                 "plans" => [
                   plan("server5", ["apply_nftables_role", "review_package_config"]),
                   plan("server7", ["apply_nftables_role"])
                 ]
               })
    end

    test "the Patroni leader is left for a human switchover" do
      assert {:leader_needs_switchover, "server4"} =
               RebootCampaign.pick(%{
                 "plans" => [plan("server4", ["apply_nftables_role", "patroni_switchover"])]
               })
    end

    test "nothing owed" do
      assert RebootCampaign.pick(%{"plans" => []}) == :nothing_to_reboot

      assert RebootCampaign.pick(%{
               "plans" => [%{"server" => "s", "steps" => [%{"action" => "restart_units"}]}]
             }) ==
               :nothing_to_reboot
    end
  end

  defp drain_recollect_tasks(attempts \\ 5)
  defp drain_recollect_tasks(0), do: :ok

  defp drain_recollect_tasks(attempts) do
    _ = :sys.get_state(Recollect.TaskSupervisor)

    case Task.Supervisor.children(Recollect.TaskSupervisor) do
      [] ->
        :ok

      children ->
        Enum.each(children, fn pid ->
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
        end)

        drain_recollect_tasks(attempts - 1)
    end
  end

  defp use_noop_recollect_embedding do
    original_embedding = Application.get_env(:recollect, :embedding, [])
    original_logger_level = Logger.level()

    Application.put_env(
      :recollect,
      :embedding,
      Keyword.put(original_embedding, :provider, OpsCenter.Support.RecollectNoopEmbeddingProvider)
    )

    Logger.configure(level: :error)

    on_exit(fn ->
      Application.put_env(:recollect, :embedding, original_embedding)
      Logger.configure(level: original_logger_level)
    end)
  end

  describe "candidates/1 skips hosts without fusebox (B-1802)" do
    test "a no_fusebox_executor plan is never a reboot candidate" do
      reboot = %{"action" => "reboot_host"}

      plans = [
        %{
          "server" => "server3",
          "steps" => [reboot],
          "human_prerequisites" => [],
          "blockers" => [%{"blocker" => "no_fusebox_executor"}]
        },
        %{
          "server" => "server5",
          "steps" => [reboot],
          "human_prerequisites" => [],
          "blockers" => []
        }
      ]

      assert [%{"server" => "server5"}] =
               RebootCampaign.candidates(%{"plans" => plans})
    end
  end
end

defmodule OpsCenter.Maintenance.RebootWaveTest do
  @moduledoc """
  B-3042 (B-3041 slice 2): the reboot wave as one idempotent call with a durable
  per-host state machine and abort record.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.RebootWave, as: Wave
  alias OpsCenter.Maintenance.RebootCampaign
  alias OpsCenter.Maintenance.RebootWave

  require Ash.Query

  @t0 ~U[2026-11-24 14:00:00.000000Z]

  # B-3045: the switchover, scripted. Answers come from app env and every call is
  # reported to the test process, so ORDER (switchover before dispatch) is asserted.
  defmodule FakeSwitchover do
    @moduledoc false
    defp cfg, do: Application.get_env(:ops_center, :reboot_wave_fake_switchover, %{})
    defp tell(msg), do: if(pid = cfg()[:pid], do: send(pid, msg))

    def preflight(leader) do
      tell({:preflight, leader})
      cfg()[:preflight] || {:ok, "server5", "patroni: server5 ready"}
    end

    def switchover(leader) do
      tell({:switchover, leader})
      cfg()[:switchover] || {:ok, "switched #{leader} -> server5"}
    end

    def quorum_fence(server) do
      tell({:quorum_fence, server})
      cfg()[:quorum] || :ok
    end

    def rejoined?(member) do
      tell({:rejoined?, member})
      cfg()[:rejoined] || :ok
    end
  end

  # B-47: the MySQL/Redis side, scripted the same way.
  defmodule FakeSqlRedis do
    @moduledoc false
    defp cfg, do: Application.get_env(:ops_center, :reboot_wave_fake_sql_redis, %{})
    defp tell(msg), do: if(pid = cfg()[:pid], do: send(pid, msg))

    def fence(server) do
      tell({:sql_fence, server})
      cfg()[:fence] || :ok
    end

    def switch(server) do
      tell({:sql_switch, server})
      cfg()[:switch] || {:ok, "MySQL primary not on #{server}; Redis master not on #{server}"}
    end

    def rejoined?(server) do
      tell({:sql_rejoined?, server})
      cfg()[:rejoined] || :ok
    end
  end

  setup do
    use_noop_recollect_embedding()
    on_exit(&drain_recollect_tasks/0)

    prev = %{
      auto: Application.get_env(:ops_center, :agent_auto_approve),
      rung: Application.get_env(:ops_center, :reboot_rung_mode),
      campaign: Application.get_env(:ops_center, :reboot_campaign)
    }

    Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])
    Application.put_env(:ops_center, :reboot_rung_mode, :authoritative)

    Application.put_env(:ops_center, :reboot_wave_attest_override, fn s ->
      {:ok, "nft ok on #{s}"}
    end)

    Application.put_env(:ops_center, :reboot_wave_dry_run_override, fn s, _ ->
      {:ok, "dry run on #{s}: WOULD reboot"}
    end)

    Application.put_env(:ops_center, :reboot_wave_switchover_mod, FakeSwitchover)
    Application.put_env(:ops_center, :reboot_wave_sql_redis_mod, FakeSqlRedis)
    # B-3044: quiet by default; tests that need work in flight script it.
    Application.put_env(:ops_center, :quiet_window, check_fun: fn _server, _opts -> quiet_answer() end)

    Application.put_env(:ops_center, :reboot_wave_fake_switchover, %{pid: self()})

    Application.put_env(:ops_center, :reboot_wave_patroni_voters, [
      "server3",
      "server4",
      "server5"
    ])

    on_exit(fn ->
      Application.put_env(:ops_center, :agent_auto_approve, prev.auto || [])
      Application.put_env(:ops_center, :reboot_rung_mode, prev.rung || :dry_run_only)
      Application.put_env(:ops_center, :reboot_campaign, prev.campaign || [])

      for k <- [
            :reboot_wave_fleet_plan_override,
            :reboot_wave_attest_override,
            :reboot_wave_dry_run_override,
            :reboot_wave_switchover_mod,
            :reboot_wave_fake_switchover,
            :reboot_wave_sql_redis_mod,
            :reboot_wave_fake_sql_redis,
            :reboot_wave_patroni_voters,
            :reboot_wave_dispatch_override,
            :quiet_window,
            :reboot_wave_quiet_answer
          ],
          do: Application.delete_env(:ops_center, k)
    end)

    :ok
  end

  # --- fixtures --------------------------------------------------------------

  defp plan(server, opts \\ []) do
    running = Keyword.get(opts, :running, "7.0.0-43-generic")
    installed = Keyword.get(opts, :installed, "7.0.0-44-generic")
    reboot? = Keyword.get(opts, :reboot, running != installed)

    %{
      "server" => server,
      "steps" => if(reboot?, do: [%{"action" => "reboot_host"}, %{"action" => "verify"}], else: []),
      "pending" => %{"kernel_running" => running, "kernel_installed" => installed},
      "cautions" =>
        if(Keyword.get(opts, :leader, false),
          do: [%{"caution" => "patroni_leader", "candidates" => ["server5"]}],
          else: []
        ),
      "human_prerequisites" => Keyword.get(opts, :prereqs, []),
      "blockers" => Keyword.get(opts, :blockers, []),
      "why" => "kernel #{running} running, #{installed} installed"
    }
  end

  defp vm_plan(server) do
    plan(server, blockers: [%{"blocker" => "no_fusebox_executor", "host_type" => "vm"}])
  end

  defp fleet(plans, blocked \\ []) do
    Application.put_env(:ops_center, :reboot_wave_fleet_plan_override, fn ->
      %{"plans" => plans, "blocked" => blocked, "order" => Enum.map(plans, & &1["server"])}
    end)
  end

  defp set_proposal_status(id, status) do
    Repo.query!("UPDATE agent_action_proposals SET status = $1 WHERE id = $2", [
      to_string(status),
      Ecto.UUID.dump!(id)
    ])
  end

  defp proposals do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == "reboot_host")
    |> Ash.read!(authorize?: false)
  end

  defp waves, do: Ash.read!(Wave, authorize?: false)

  defp quiet_answer, do: Application.get_env(:ops_center, :reboot_wave_quiet_answer, :ok)

  defp not_quiet(code, detail), do: Application.put_env(:ops_center, :reboot_wave_quiet_answer, {:wait, code, detail})

  defp now_quiet, do: Application.delete_env(:ops_center, :reboot_wave_quiet_answer)

  # B-3046: a real wave first waits on ONE human approval. Start it, approve its
  # gate as a PERSON (never the policy approver), and take the first step.
  defp start_real(now) do
    {:ok, %{"outcome" => outcome, "wave" => wave}} = RebootWave.start(dry_run: false, now: now)
    approve_gate(wave["approval_proposal_id"])
    {:ok, %{"outcome" => outcome, "wave" => RebootWave.wave_map(RebootWave.tick(now))}}
  end

  defp approve_gate(id, by \\ "operator@example.com") do
    Repo.query!(
      "UPDATE agent_action_proposals SET status = 'approved', approved_by_email = $1, approved_at = now() WHERE id = $2",
      [by, Ecto.UUID.dump!(id)]
    )
  end

  defp gate_proposals do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == "reboot_wave")
    |> Ash.read!(authorize?: false)
  end

  # --- targets (pure) ----------------------------------------------------------

  describe "targets/1" do
    test "server hosts owing a reboot are pending in fleet order; a vm is excluded, never walked" do
      %{hosts: hosts, blocked: blocked} =
        RebootWave.targets(%{
          "plans" => [
            plan("server6"),
            plan("server7", reboot: false),
            plan("server4", leader: true)
          ],
          "blocked" => [vm_plan("server3")]
        })

      assert Enum.map(hosts, &{&1["server"], &1["state"]}) ==
               [{"server6", "pending"}, {"server4", "pending"}, {"server3", "excluded"}]

      assert Enum.find(hosts, &(&1["server"] == "server3"))["reason"] =~ "vm_no_fusebox_executor"
      assert blocked == []
    end

    test "a BLOCKED server host is returned as blocked, not silently skipped" do
      stale = plan("server5", blockers: [%{"blocker" => "host_fact_stale"}])
      %{blocked: blocked} = RebootWave.targets(%{"plans" => [], "blocked" => [stale]})
      assert blocked == [%{"server" => "server5", "blockers" => ["host_fact_stale"]}]
    end

    test "target_key is the sorted server@kernel set and ignores excluded vms" do
      %{hosts: hosts} =
        RebootWave.targets(%{
          "plans" => [plan("server6"), plan("server4")],
          "blocked" => [vm_plan("server3")]
        })

      assert RebootWave.target_key(hosts) == "server4@7.0.0-44-generic,server6@7.0.0-44-generic"
    end
  end

  # --- dry run ------------------------------------------------------------------

  describe "dry run" do
    test "records a verdict per host, checks the leader's switchover, reboots nothing" do
      fleet([plan("server6"), plan("server4", leader: true)], [vm_plan("server3")])

      {:ok, %{"outcome" => "dry_run_completed", "wave" => wave}} =
        RebootWave.start(dry_run: true, now: @t0)

      states = Map.new(wave["hosts"], &{&1["server"], &1["state"]})
      assert states == %{"server6" => "passed", "server4" => "passed", "server3" => "excluded"}

      assert Enum.find(wave["hosts"], &(&1["server"] == "server4"))["reason"] =~ "server5 ready"
      assert_received {:preflight, "server4"}
      refute_received {:switchover, _}, "a dry run never moves the leader"

      assert wave["status"] == "completed"
      assert wave["dry_run"]
      assert proposals() == [], "a dry run must author no reboot proposal"
    end

    test "B-3045: a leader with no safe candidate is refused by code" do
      fleet([plan("server4", leader: true)])

      Application.put_env(:ops_center, :reboot_wave_fake_switchover, %{
        preflight: {:refuse, "no_switchover_candidate", "server5 lag 4096"}
      })

      {:ok, %{"wave" => wave}} = RebootWave.start(dry_run: true, now: @t0)
      assert [%{"state" => "refused", "reason" => "no_switchover_candidate" <> _}] = wave["hosts"]
    end

    test "a refused precondition is recorded with its code" do
      fleet([plan("server6")])

      Application.put_env(:ops_center, :reboot_wave_attest_override, fn _ ->
        {:error, {:config_drift, ["host_config_drift/server6"]}}
      end)

      {:ok, %{"wave" => wave}} = RebootWave.start(dry_run: true, now: @t0)
      assert [%{"state" => "refused", "reason" => "nftables_not_attested" <> _}] = wave["hosts"]
    end

    test "repeated within 15 minutes for the same targets, it returns the recent one" do
      fleet([plan("server6")])

      {:ok, %{"wave" => first}} = RebootWave.start(dry_run: true, now: @t0)

      {:ok, %{"outcome" => "recent_dry_run", "wave" => again}} =
        RebootWave.start(dry_run: true, now: DateTime.shift(@t0, minute: 5))

      assert again["id"] == first["id"]
      assert length(waves()) == 1
    end

    test "nothing to reboot is an answer, not an empty wave" do
      fleet([plan("server6", reboot: false)])

      assert {:ok, %{"outcome" => "nothing_to_reboot", "wave" => nil}} =
               RebootWave.start(now: @t0)

      assert waves() == []
    end
  end

  # --- real wave ------------------------------------------------------------------

  describe "real wave" do
    test "refused outright while REBOOT_RUNG_MODE is not authoritative" do
      Application.put_env(:ops_center, :reboot_rung_mode, :dry_run_only)
      fleet([plan("server6")])

      assert {:ok, %{"outcome" => "refused", "reason" => "reboot_actuation_disabled" <> _}} =
               RebootWave.start(dry_run: false, now: @t0)

      assert waves() == []
    end

    test "refused when a server host owing a reboot is blocked" do
      fleet([plan("server6")], [plan("server5", blockers: [%{"blocker" => "host_fact_stale"}])])

      assert {:ok, %{"outcome" => "refused", "reason" => "host_blocked: server5" <> _}} =
               RebootWave.start(dry_run: false, now: @t0)
    end

    test "starts ONE wave, raises the first host's proposal, and a second call resumes it" do
      fleet([plan("server6"), plan("server7")])

      {:ok, %{"outcome" => "started", "wave" => wave}} =
        start_real(@t0)

      assert wave["status"] == "active"

      assert [%{"state" => "awaiting_approval", "proposal_id" => pid}, %{"state" => "pending"}] =
               wave["hosts"]

      assert [%{id: ^pid, tool_args: %{"server" => "server6", "wave_id" => _}}] = proposals()

      {:ok, %{"outcome" => "resumed", "wave" => again}} =
        RebootWave.start(dry_run: false, now: @t0)

      assert again["id"] == wave["id"]
      assert length(waves()) == 1
      assert length(proposals()) == 1, "a repeated kick-off must not raise a second proposal"
    end

    test "the one-active-wave index refuses a second active row outright" do
      attrs = %{
        target_key: "server6@x",
        dry_run: false,
        status: :active,
        active_slot: true,
        hosts: []
      }

      {:ok, _} = Wave.create_wave(attrs, authorize?: false)
      assert {:error, _} = Wave.create_wave(%{attrs | target_key: "server7@x"}, authorize?: false)
    end

    test "walks host by host: verified host is done, then the next host is raised" do
      fleet([plan("server6"), plan("server7")])

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid} | _]}}} =
        start_real(@t0)

      # The reboot was dispatched (by the approver, or slice 5's policy).
      set_proposal_status(pid, :executed)
      w = RebootWave.tick(@t0)
      assert Enum.at(w.hosts, 0)["state"] == "verifying"

      # Not yet back on the new kernel: wait, do not advance.
      w = RebootWave.tick(DateTime.shift(@t0, minute: 5))
      assert Enum.at(w.hosts, 0)["state"] == "verifying"

      # server6 now runs the new kernel.
      fleet([plan("server6", running: "7.0.0-44-generic"), plan("server7")])
      w = RebootWave.tick(DateTime.shift(@t0, minute: 10))
      assert Enum.at(w.hosts, 0)["state"] == "done"

      w = RebootWave.tick(DateTime.shift(@t0, minute: 12))
      assert Enum.at(w.hosts, 1)["state"] == "awaiting_approval"
      assert length(proposals()) == 2
    end

    test "aborts the WHOLE wave on a failed preflight mid-wave, durably, and frees the slot" do
      fleet([plan("server6"), plan("server4", leader: true)])

      Application.put_env(:ops_center, :reboot_wave_fake_switchover, %{
        preflight: {:refuse, "no_switchover_candidate", "server5 lag 4096"}
      })

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid} | _]}}} =
        start_real(@t0)

      set_proposal_status(pid, :executed)
      RebootWave.tick(@t0)
      fleet([plan("server6", running: "7.0.0-44-generic"), plan("server4", leader: true)])
      RebootWave.tick(DateTime.shift(@t0, minute: 10))

      w = RebootWave.tick(DateTime.shift(@t0, minute: 12))

      assert w.status == :aborted
      assert w.active_slot == nil
      assert w.abort_reason =~ "server4: no_switchover_candidate"
      assert Enum.map(w.hosts, & &1["state"]) == ["done", "aborted"]
      assert Enum.any?(w.events, &(&1["kind"] == "aborted"))
      assert length(proposals()) == 1, "no proposal for the host that failed preflight"

      # Resume: a NEW wave from live facts; server6 is no longer a target, so a
      # resume cannot double-reboot it.
      {:ok, %{"outcome" => "started", "wave" => next}} =
        RebootWave.start(dry_run: false, now: DateTime.shift(@t0, minute: 20))

      assert next["target_key"] == "server4@7.0.0-44-generic"
    end

    test "B-3045: an approved leader is switched over FIRST, then dispatched, then must rejoin" do
      fleet([plan("server4", leader: true)])
      me = self()

      Application.put_env(:ops_center, :reboot_wave_dispatch_override, fn p, _ ->
        send(me, :dispatched)
        {:ok, %{p | status: :executed}}
      end)

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid, "patroni_member" => true}]}}} =
        start_real(@t0)

      set_proposal_status(pid, :approved)
      w = RebootWave.tick(@t0)

      # Mailbox order is call order: the switchover strictly before the dispatch.
      {:messages, msgs} = Process.info(self(), :messages)
      relevant = Enum.filter(msgs, &(&1 == :dispatched or match?({:switchover, _}, &1)))
      assert relevant == [{:switchover, "server4"}, :dispatched]
      assert Enum.at(w.hosts, 0)["state"] == "verifying"
      assert RebootWave.patroni_hold?(), "PatroniMember stands down while the member reboots"

      # New kernel, but Patroni not yet streaming again: wait.
      Application.put_env(:ops_center, :reboot_wave_fake_switchover, %{
        pid: me,
        rejoined: {:pending, "server4 is replica/starting"}
      })

      fleet([plan("server4", running: "7.0.0-44-generic")])
      w = RebootWave.tick(DateTime.shift(@t0, minute: 10))
      assert Enum.at(w.hosts, 0)["state"] == "verifying"

      Application.put_env(:ops_center, :reboot_wave_fake_switchover, %{pid: me})
      w = RebootWave.tick(DateTime.shift(@t0, minute: 12))
      assert Enum.at(w.hosts, 0)["state"] == "done"
      refute RebootWave.patroni_hold?()
    end

    test "B-3045: a failed switchover aborts the wave and never dispatches the reboot" do
      fleet([plan("server4", leader: true)])
      me = self()

      Application.put_env(:ops_center, :reboot_wave_dispatch_override, fn p, _ ->
        send(me, :dispatched)
        {:ok, %{p | status: :executed}}
      end)

      Application.put_env(:ops_center, :reboot_wave_fake_switchover, %{
        pid: me,
        switchover: {:error, "switchover_not_verified", "server5 never led"}
      })

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid}]}}} =
        start_real(@t0)

      set_proposal_status(pid, :approved)
      w = RebootWave.tick(@t0)

      assert w.status == :aborted
      assert w.abort_reason =~ "server4: switchover_not_verified"
      refute_received :dispatched
    end

    test "B-3046: a real wave raises ONE gate and walks nothing until a person approves it" do
      fleet([plan("server6"), plan("server4", leader: true)], [vm_plan("server3")])

      {:ok, %{"outcome" => "started", "wave" => wave}} =
        RebootWave.start(dry_run: false, now: @t0)

      assert [%{id: gate_id, status: :awaiting_approval, risk_level: :guarded} = gate] =
               gate_proposals()

      assert wave["approval_proposal_id"] == gate_id
      assert gate.tool_args["hosts"] == ["server6", "server4"], "the vm is not in the walk"
      assert gate.proposed_action =~ "server4"
      assert gate.proposed_action =~ "switched over first"
      assert Enum.all?(wave["hosts"], &(&1["state"] in ["pending", "excluded"]))
      assert proposals() == [], "no host proposal before the wave is approved"

      # Ticking while it waits changes nothing.
      w = RebootWave.tick(DateTime.shift(@t0, minute: 5))
      assert w.status == :active
      assert proposals() == []

      # A person approves the wave once: the first host's reboot is approved by
      # the wave's policy, with no second click.
      approve_gate(gate_id)
      w = RebootWave.tick(DateTime.shift(@t0, minute: 6))
      assert Enum.at(w.hosts, 0)["state"] == "awaiting_approval"
      assert [%{status: :approved, approved_by_email: "policy:auto-approve"}] = proposals()
    end

    test "B-3046: a rejected wave approval aborts the wave before any host" do
      fleet([plan("server6")])
      {:ok, %{"wave" => wave}} = RebootWave.start(dry_run: false, now: @t0)

      Repo.query!(
        "UPDATE agent_action_proposals SET status = 'rejected', approval_reason = 'not today' WHERE id = $1",
        [
          Ecto.UUID.dump!(wave["approval_proposal_id"])
        ]
      )

      w = RebootWave.tick(@t0)
      assert w.status == :aborted
      assert w.abort_reason =~ "wave approval rejected: not today"
      assert proposals() == []
    end

    test "B-3046: a gate approved by POLICY is not a human approval; hosts stay human-gated" do
      fleet([plan("server6")])
      {:ok, %{"wave" => wave}} = RebootWave.start(dry_run: false, now: @t0)
      approve_gate(wave["approval_proposal_id"], "policy:auto-approve")

      w = RebootWave.tick(@t0)
      assert Enum.at(w.hosts, 0)["state"] == "awaiting_approval"
      assert [%{status: :awaiting_approval}] = proposals()
    end

    test "B-3047: a Patroni voter whose peer voter is down is refused (raft quorum)" do
      fleet([plan("server5")])

      Application.put_env(:ops_center, :reboot_wave_fake_switchover, %{
        pid: self(),
        quorum: {:refuse, "raft_quorum_at_risk", "server3 (absent from the majority view)"}
      })

      {:ok, %{"wave" => wave}} = RebootWave.start(dry_run: true, now: @t0)
      assert [%{"state" => "refused", "reason" => "raft_quorum_at_risk" <> _}] = wave["hosts"]
      assert_received {:quorum_fence, "server5"}
    end

    test "B-47: a host whose reboot would cost the MySQL or Redis majority is refused" do
      fleet([plan("server6")])

      Application.put_env(:ops_center, :reboot_wave_fake_sql_redis, %{
        pid: self(),
        fence: {:refuse, "mysql_majority_at_risk", "MySQL: 2 of 3 members ONLINE"}
      })

      {:ok, %{"wave" => wave}} = RebootWave.start(dry_run: true, now: @t0)
      assert [%{"state" => "refused", "reason" => "mysql_majority_at_risk" <> _}] = wave["hosts"]
      assert_received {:sql_fence, "server6"}
      refute_received {:sql_switch, _}
    end

    test "B-47: an approved host has its MySQL primary and Redis master moved after Patroni, then dispatched" do
      fleet([plan("server4", leader: true)])
      me = self()
      Application.put_env(:ops_center, :reboot_wave_fake_sql_redis, %{pid: me})

      Application.put_env(:ops_center, :reboot_wave_dispatch_override, fn p, _ ->
        send(me, :dispatched)
        {:ok, %{p | status: :executed}}
      end)

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid}]}}} = start_real(@t0)
      set_proposal_status(pid, :approved)
      w = RebootWave.tick(@t0)

      {:messages, msgs} = Process.info(self(), :messages)

      relevant =
        Enum.filter(
          msgs,
          &(&1 == :dispatched or match?({:switchover, _}, &1) or match?({:sql_switch, _}, &1))
        )

      assert relevant == [{:switchover, "server4"}, {:sql_switch, "server4"}, :dispatched]
      assert Enum.at(w.hosts, 0)["state"] == "verifying"
    end

    test "B-47: a failed MySQL/Redis switch aborts the wave and never dispatches" do
      fleet([plan("server6")])
      me = self()

      Application.put_env(:ops_center, :reboot_wave_dispatch_override, fn p, _ ->
        send(me, :dispatched)
        {:ok, %{p | status: :executed}}
      end)

      Application.put_env(:ops_center, :reboot_wave_fake_sql_redis, %{
        pid: me,
        switch: {:error, "mysql_switch_unverified", "server7 is not the primary within 30 s"}
      })

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid}]}}} = start_real(@t0)
      set_proposal_status(pid, :approved)
      w = RebootWave.tick(@t0)

      assert w.status == :aborted
      assert w.abort_reason =~ "server6: mysql_switch_unverified"
      refute_received :dispatched
    end

    test "B-47: the MySQL/Redis fence is re-checked at dispatch" do
      fleet([plan("server6")])
      me = self()

      Application.put_env(:ops_center, :reboot_wave_dispatch_override, fn p, _ ->
        send(me, :dispatched)
        {:ok, %{p | status: :executed}}
      end)

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid}]}}} = start_real(@t0)

      Application.put_env(:ops_center, :reboot_wave_fake_sql_redis, %{
        pid: me,
        fence: {:refuse, "redis_replicas_at_risk", "Redis: master server7 has 1 of 2 replicas"}
      })

      set_proposal_status(pid, :approved)
      w = RebootWave.tick(@t0)

      assert w.status == :aborted
      assert w.abort_reason =~ "server6: redis_replicas_at_risk"
      refute_received {:sql_switch, _}
      refute_received :dispatched
    end

    test "B-47: a rebooted host is done only once its MySQL and Redis members are back" do
      fleet([plan("server6")])
      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid}]}}} = start_real(@t0)
      set_proposal_status(pid, :executed)
      RebootWave.tick(@t0)

      Application.put_env(:ops_center, :reboot_wave_fake_sql_redis, %{
        pid: self(),
        rejoined: {:pending, "MySQL: 2 of 3 members ONLINE (server6 RECOVERING)"}
      })

      fleet([plan("server6", running: "7.0.0-44-generic")])
      w = RebootWave.tick(DateTime.shift(@t0, minute: 10))
      assert Enum.at(w.hosts, 0)["state"] == "verifying"
      assert_received {:sql_rejoined?, "server6"}

      Application.put_env(:ops_center, :reboot_wave_fake_sql_redis, %{})
      w = RebootWave.tick(DateTime.shift(@t0, minute: 12))
      assert Enum.at(w.hosts, 0)["state"] == "done"
    end

    test "B-3047: a non-Patroni host never asks the quorum fence" do
      fleet([plan("server6")])

      {:ok, %{"wave" => %{"hosts" => [%{"state" => "passed"}]}}} =
        RebootWave.start(dry_run: true, now: @t0)

      refute_received {:quorum_fence, _}
    end

    test "B-3047: the fence is re-checked at dispatch; a voter lost since approval aborts, no dispatch" do
      fleet([plan("server5")])
      me = self()

      Application.put_env(:ops_center, :reboot_wave_dispatch_override, fn p, _ ->
        send(me, :dispatched)
        {:ok, %{p | status: :executed}}
      end)

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid}]}}} = start_real(@t0)

      # Between approval and dispatch a human took server3 down for its reboot.
      Application.put_env(:ops_center, :reboot_wave_fake_switchover, %{
        pid: me,
        quorum: {:refuse, "raft_quorum_at_risk", "server3 (absent from the majority view)"}
      })

      set_proposal_status(pid, :approved)
      w = RebootWave.tick(@t0)

      assert w.status == :aborted
      assert w.abort_reason =~ "server5: raft_quorum_at_risk"
      refute_received :dispatched
    end

    test "B-3044: work in flight HOLDS the host (no proposal), logged once, then proceeds when quiet" do
      fleet([plan("server4")])
      not_quiet("tenant_job_running", "example_app ReparseRunFilesWorker (150 min)")

      {:ok, %{"wave" => wave}} = start_real(@t0)
      host = hd(wave["hosts"])
      assert host["state"] == "pending"
      assert host["waiting_on"] =~ "tenant_job_running"
      assert proposals() == []

      # Same job, running longer: the same blocker, so no new event (2026-11-24:
      # the raw text changed every tick and logged ~45 lines for one wait).
      not_quiet("tenant_job_running", "example_app ReparseRunFilesWorker (152 min)")
      w = RebootWave.tick(DateTime.shift(@t0, minute: 30))
      assert w.status == :active

      assert Enum.count(w.events, &(&1["kind"] == "waiting")) == 1,
             "one event per blocker, not per tick"

      now_quiet()
      w = RebootWave.tick(DateTime.shift(@t0, minute: 32))
      assert hd(w.hosts)["state"] == "awaiting_approval"
      refute Map.has_key?(hd(w.hosts), "waiting_on")
      assert length(proposals()) == 1
    end

    test "B-3044: a host that never goes quiet aborts after the bounded wait, naming the blocker" do
      fleet([plan("server4")])
      not_quiet("build_in_flight", "1 build(s) running or queued on the host")
      {:ok, _} = start_real(@t0)

      w = RebootWave.tick(DateTime.shift(@t0, hour: 4))
      assert w.status == :aborted
      assert w.abort_reason =~ "server4: quiet_window_timeout after"
      assert w.abort_reason =~ "build_in_flight"
    end

    test "B-3044: re-checked at dispatch — an approved reboot is HELD, not dispatched, while busy" do
      fleet([plan("server6")])
      me = self()

      Application.put_env(:ops_center, :reboot_wave_dispatch_override, fn p, _ ->
        send(me, :dispatched)
        {:ok, %{p | status: :executed}}
      end)

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid}]}}} = start_real(@t0)
      set_proposal_status(pid, :approved)

      not_quiet("deploy_in_flight", "not converged on the host: blog/default")
      w = RebootWave.tick(@t0)
      assert hd(w.hosts)["state"] == "awaiting_approval"
      refute_received :dispatched

      now_quiet()
      w = RebootWave.tick(DateTime.shift(@t0, minute: 2))
      assert hd(w.hosts)["state"] == "verifying"
      assert_received :dispatched
    end

    test "B-3044: the dry run reports a busy host as waiting, not refused" do
      fleet([plan("server6")])
      not_quiet("backup_in_flight", "running: ops_center DatabaseBackup (10 min)")

      {:ok, %{"wave" => wave}} = RebootWave.start(dry_run: true, now: @t0)
      assert [%{"state" => "waiting", "reason" => "backup_in_flight" <> _}] = wave["hosts"]
    end

    test "a rejected proposal aborts the wave" do
      fleet([plan("server6"), plan("server7")])

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid} | _]}}} =
        start_real(@t0)

      set_proposal_status(pid, :rejected)
      w = RebootWave.tick(@t0)

      assert w.status == :aborted
      assert w.abort_reason =~ "server6: proposal rejected"
      assert Enum.at(w.hosts, 1)["state"] == "pending", "the next host is never touched"
    end

    test "a host that never proves its new kernel aborts after the deadline" do
      fleet([plan("server6")])

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid}]}}} =
        start_real(@t0)

      set_proposal_status(pid, :executed)
      RebootWave.tick(@t0)

      w = RebootWave.tick(DateTime.shift(@t0, minute: 80))
      assert w.status == :aborted
      assert w.abort_reason =~ "not verified within 75 min"
    end

    test "a finished wave for the same targets is a no-op" do
      fleet([plan("server6")])

      {:ok, %{"wave" => %{"hosts" => [%{"proposal_id" => pid}]}}} =
        start_real(@t0)

      set_proposal_status(pid, :executed)
      RebootWave.tick(@t0)
      fleet([plan("server6", running: "7.0.0-44-generic")])
      RebootWave.tick(DateTime.shift(@t0, minute: 10))
      %{status: :completed} = RebootWave.tick(DateTime.shift(@t0, minute: 12))

      # The facts lag: the planner still shows the old target for a moment.
      fleet([plan("server6")])

      assert {:ok, %{"outcome" => "already_done"}} =
               RebootWave.start(dry_run: false, now: DateTime.shift(@t0, minute: 13))
    end

    test "the legacy RebootCampaign defers while a wave is active" do
      Application.put_env(:ops_center, :reboot_campaign, mode: :propose)
      fleet([plan("server6")])
      {:ok, _} = RebootWave.start(dry_run: false, now: @t0)

      assert RebootCampaign.tick(@t0) == :wave_active
    end
  end

  test "status/0 prefers the latest REAL wave over a later dry run (2026-11-24)" do
    {:ok, real} =
      Wave.create_wave(%{target_key: "server4@k", dry_run: false, status: :completed, hosts: []},
        authorize?: false
      )

    Process.sleep(5)

    {:ok, _dry} =
      Wave.create_wave(%{target_key: "server4@k", dry_run: true, status: :completed, hosts: []},
        authorize?: false
      )

    assert %{"wave" => %{"id" => id}} = RebootWave.status()
    assert id == real.id
  end

  test "blocker_key/1 ignores running minutes and job order" do
    a = "tenant_job_running: running on the host: example_app A (2 min), example_app B (40 min)"
    b = "tenant_job_running: running on the host: example_app B (42 min), example_app A (4 min)"
    assert RebootWave.blocker_key(a) == RebootWave.blocker_key(b)

    refute RebootWave.blocker_key(a) ==
             RebootWave.blocker_key("deploy_in_flight: not converged on the host: blog/default")
  end

  test "status/0 reports the active or latest wave" do
    assert %{"wave" => nil} = RebootWave.status()
    fleet([plan("server6")])
    {:ok, %{"wave" => %{"id" => id}}} = RebootWave.start(dry_run: true, now: @t0)
    assert %{"wave" => %{"id" => ^id}} = RebootWave.status()
  end

  # Same local helpers as reboot_campaign_test.exs: authoring a proposal writes a
  # Recollect memory asynchronously, which must not outlive the sandbox.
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
end

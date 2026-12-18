defmodule OpsCenter.Agent.ExecutorTest do
  use OpsCenter.DataCase, async: false

  import Ecto.Query

  alias OpsCenter.Agent.Executor
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.Factory
  alias OpsCenter.Repo
  alias Recollect.Schema.Entry

  require Ash.Query

  setup do
    use_noop_recollect_embedding()
    on_exit(&drain_recollect_tasks/0)
    :ok
  end

  test "executes an approved alert acknowledgement once and records outcome memory" do
    admin = Factory.create!(:admin)
    alert = create_alert!(admin)

    proposal =
      approved_proposal!(admin, "acknowledge_alert", %{"alert_id" => alert.id, "minutes" => 10})

    assert {:ok, executed} = Executor.execute(proposal, admin)
    assert executed.status == :executed
    assert executed.idempotency_key == Executor.idempotency_key(executed)
    assert executed.outcome =~ "acknowledged alert"

    {:ok, updated_alert} = Alert.get(alert.id, actor: admin)
    assert updated_alert.status == :acknowledged
    assert updated_alert.acknowledged_until

    assert {:ok, same} = Executor.execute(executed, admin)
    assert same.id == executed.id

    assert Repo.aggregate(
             from(e in Entry,
               where: e.source_id == ^"agent_action_proposal:#{executed.id}:executed"
             ),
             :count
           ) == 1

    drain_recollect_tasks()
  end

  test "attaches diagnosis to a log finding without duplicating on retry" do
    admin = Factory.create!(:admin)
    finding = create_log_finding!(admin)

    proposal =
      approved_proposal!(admin, "attach_log_finding_diagnosis", %{"finding_id" => finding.id},
        diagnosis: "Scheduler missed the expected run window.",
        proposed_action: "Attach diagnosis for operator review."
      )

    assert {:ok, executed} = Executor.execute(proposal, admin)
    assert executed.status == :executed

    {:ok, updated_finding} = LogFinding.get(finding.id, actor: admin)
    assert updated_finding.agent_context =~ "Agent proposal #{proposal.id}"
    assert updated_finding.agent_context =~ "Scheduler missed the expected run window."

    assert {:ok, _same} = Executor.execute(executed, admin)
    {:ok, retried_finding} = LogFinding.get(finding.id, actor: admin)
    assert count_occurrences(retried_finding.agent_context, "Agent proposal #{proposal.id}") == 1

    drain_recollect_tasks()
  end

  test "draft proposals cannot execute" do
    admin = Factory.create!(:admin)

    {:ok, proposal} =
      Proposals.create(
        %{
          proposed_action: "Inspect active deployments.",
          tool_name: "active_deployments"
        },
        admin
      )

    assert {:ok, failed} = Executor.execute(proposal, admin)
    assert failed.status == :failed
    assert failed.outcome =~ "not approved"

    drain_recollect_tasks()
  end

  test "stale approved proposals cannot execute" do
    admin = Factory.create!(:admin)
    alert = create_alert!(admin)
    proposal = approved_proposal!(admin, "acknowledge_alert", %{"alert_id" => alert.id})
    stale_at = DateTime.shift(DateTime.utc_now(), hour: -25)

    {_count, nil} =
      Repo.update_all(from(p in AgentActionProposal, where: p.id == ^proposal.id),
        set: [approved_at: stale_at]
      )

    {:ok, stale} = AgentActionProposal.get(proposal.id, actor: admin)

    assert {:ok, failed} = Executor.execute(stale, admin)
    assert failed.status == :failed
    assert failed.outcome =~ "stale"

    drain_recollect_tasks()
  end

  test "operator feedback is persisted and remembered" do
    admin = Factory.create!(:admin)
    alert = create_alert!(admin)
    proposal = approved_proposal!(admin, "acknowledge_alert", %{"alert_id" => alert.id})

    {:ok, executed} = Executor.execute(proposal, admin)
    {:ok, marked} = Executor.mark_outcome_feedback(executed, :good, admin)

    assert marked.outcome_feedback == :good
    assert marked.outcome_feedback_at

    {:ok, reloaded} = AgentActionProposal.get(marked.id, actor: admin)
    assert reloaded.outcome_feedback == :good
    assert reloaded.outcome_feedback_at

    drain_recollect_tasks()
  end

  # --- B-1567: restart_host_unit through the maintenance fences -------------

  describe "restart_host_unit (B-1567)" do
    setup do
      calls = :ets.new(:executor_rpc_calls, [:public, :bag])

      rpc_fun = fn _node, module, function, args, _timeout ->
        :ets.insert(calls, {:call, module, function, args})

        case {module, function} do
          {Fusebox.Systemd, :allowed_services} -> ["fail2ban", "podman"]
          {Fusebox.Systemd, :action} -> if(:restart in args, do: :ok, else: {:ok, :active})
        end
      end

      host = %{
        server: "server6",
        status: :online,
        class: "build_hosts",
        collected_at: DateTime.utc_now(),
        kernel_stale: false,
        reboot_required: false,
        updates: %{
          "services_need_restart" => ["fail2ban.service"],
          "package_scan_age_s" => 60
        },
        sole_replica_projects: [],
        builds_in_flight: 0,
        runs_patroni: false
      }

      fleet = %{
        now: DateTime.utc_now(),
        patroni: %{reachable: true, divergent: false, members: []},
        peers: []
      }

      Application.put_env(:ops_center, :maintenance_fusebox_rpc_override, rpc_fun)
      Application.put_env(:ops_center, :maintenance_observe_override, fn -> {[host], fleet} end)

      on_exit(fn ->
        Application.delete_env(:ops_center, :maintenance_fusebox_rpc_override)
        Application.delete_env(:ops_center, :maintenance_observe_override)
      end)

      {:ok, calls: calls}
    end

    test "an approved proposal restarts an owed unit and records the verify", %{calls: calls} do
      admin = Factory.create!(:admin)

      proposal =
        approved_proposal!(admin, "restart_host_unit", %{
          "server" => "server6",
          "unit" => "fail2ban.service"
        })

      assert {:ok, executed} = Executor.execute(proposal, admin)
      assert executed.status == :executed
      assert executed.outcome =~ "restarted fail2ban.service on server6"

      assert [{:call, Fusebox.Systemd, :action, [:restart, "fail2ban"]}] =
               calls
               |> :ets.tab2list()
               |> Enum.filter(&match?({:call, _, :action, [:restart, _]}, &1))

      drain_recollect_tasks()
    end

    test "a step the recomputed plan no longer owes is refused, not executed" do
      admin = Factory.create!(:admin)

      proposal =
        approved_proposal!(admin, "restart_host_unit", %{
          "server" => "server6",
          "unit" => "podman.service"
        })

      assert {:ok, failed} = Executor.execute(proposal, admin)
      assert failed.status == :failed
      assert failed.outcome =~ "unit_not_owed"

      drain_recollect_tasks()
    end

    test "B-2556: an approved incident proposal carries its link to the dispatcher", %{
      calls: calls
    } do
      admin = Factory.create!(:admin)
      now = DateTime.utc_now()

      situation =
        OpsCenter.Insight.Situation.create!(
          %{
            key: "single:#{System.unique_integer([:positive])}",
            status: :open,
            rule: "single",
            rules: ["single"],
            members: [],
            member_count: 1,
            entities: ["service:podman", "server:server6"],
            projects: [],
            blast_radius: 0,
            evidence: [],
            first_seen_at: now,
            last_seen_at: now,
            score: 30,
            band: "P2",
            scorer_version: 4
          },
          authorize?: false
        )

      # podman is NOT owed (only fail2ban is); the link is what allows it.
      proposal =
        approved_proposal!(admin, "restart_host_unit", %{
          "server" => "server6",
          "unit" => "podman.service",
          "reason" => "incident",
          "situation_id" => situation.id
        })

      assert {:ok, executed} = Executor.execute(proposal, admin)
      assert executed.status == :executed, executed.outcome
      assert executed.outcome =~ "incident restart of podman.service on server6"

      assert [{:call, Fusebox.Systemd, :action, [:restart, "podman"]}] =
               calls
               |> :ets.tab2list()
               |> Enum.filter(&match?({:call, _, :action, [:restart, _]}, &1))

      drain_recollect_tasks()
    end

    test "a proposal missing its unit fails closed" do
      admin = Factory.create!(:admin)

      proposal = approved_proposal!(admin, "restart_host_unit", %{"server" => "server6"})

      assert {:ok, failed} = Executor.execute(proposal, admin)
      assert failed.status == :failed
      assert failed.outcome =~ "missing_unit"

      drain_recollect_tasks()
    end
  end

  describe "rebuild_guest_image (B-1599)" do
    test "an approved rebuild of an unknown project fails closed with the refusal" do
      admin = Factory.create!(:admin)

      proposal =
        approved_proposal!(admin, "rebuild_guest_image", %{"project" => "no-such-project"})

      assert {:ok, failed} = Executor.execute(proposal, admin)
      assert failed.status == :failed
      assert failed.outcome =~ "rebuild_guest_image refused"
      assert failed.outcome =~ "unknown_project"

      drain_recollect_tasks()
    end

    test "a proposal missing its project fails closed" do
      admin = Factory.create!(:admin)
      proposal = approved_proposal!(admin, "rebuild_guest_image", %{})

      assert {:ok, failed} = Executor.execute(proposal, admin)
      assert failed.status == :failed
      assert failed.outcome =~ "missing_project"

      drain_recollect_tasks()
    end
  end

  describe "recycle_vm (B-1609)" do
    test "an approved recycle of an unknown project fails closed with the refusal" do
      admin = Factory.create!(:admin)

      proposal =
        approved_proposal!(admin, "recycle_vm", %{
          "project" => "no-such-project",
          "server" => "server4"
        })

      assert {:ok, failed} = Executor.execute(proposal, admin)
      assert failed.status == :failed
      assert failed.outcome =~ "recycle_vm refused"
      assert failed.outcome =~ "unknown_project"

      drain_recollect_tasks()
    end

    test "a proposal missing its server fails closed" do
      admin = Factory.create!(:admin)
      proposal = approved_proposal!(admin, "recycle_vm", %{"project" => "blog"})

      assert {:ok, failed} = Executor.execute(proposal, admin)
      assert failed.status == :failed
      assert failed.outcome =~ "missing_server"

      drain_recollect_tasks()
    end
  end

  describe "apply_host_updates (B-1571)" do
    setup do
      calls = :ets.new(:executor_apply_rpc_calls, [:public, :bag])

      rpc_fun = fn _node, module, function, args, _timeout ->
        :ets.insert(calls, {:call, module, function, args})

        {Fusebox.HostUpdates, :apply} = {module, function}

        {:ok,
         %{
           snapshots: ["rpool/ROOT/ubuntu@pre-apt-b1571-x"],
           before: [{"policykit-1", "126-2ubuntu0"}],
           after: [{"policykit-1", "126-2ubuntu0.1"}],
           apt_output_tail: "done"
         }}
      end

      host = %{
        server: "server6",
        status: :online,
        class: "build_hosts",
        collected_at: DateTime.utc_now(),
        kernel_stale: false,
        reboot_required: false,
        updates: %{
          "upgradable_count" => 2,
          "upgradable_security_count" => 1,
          "package_scan_age_s" => 60,
          "services_need_restart" => [],
          "config_review_pending" => []
        },
        sole_replica_projects: [],
        builds_in_flight: 0,
        runs_patroni: false
      }

      fleet = %{
        now: DateTime.utc_now(),
        patroni: %{reachable: true, divergent: false, members: []},
        peers: []
      }

      Application.put_env(:ops_center, :maintenance_fusebox_rpc_override, rpc_fun)
      Application.put_env(:ops_center, :maintenance_observe_override, fn -> {[host], fleet} end)

      on_exit(fn ->
        Application.delete_env(:ops_center, :maintenance_fusebox_rpc_override)
        Application.delete_env(:ops_center, :maintenance_observe_override)
      end)

      {:ok, calls: calls}
    end

    test "an approved proposal applies the explicit list and records the rollback anchor", %{
      calls: calls
    } do
      admin = Factory.create!(:admin)

      proposal =
        approved_proposal!(admin, "apply_host_updates", %{
          "server" => "server6",
          "packages" => ["policykit-1=126-2ubuntu0.1"]
        })

      assert {:ok, executed} = Executor.execute(proposal, admin)
      assert executed.status == :executed
      assert executed.outcome =~ "applied 1 package spec(s) on server6"
      assert executed.outcome =~ "rollback anchor"

      assert [{:call, Fusebox.HostUpdates, :apply, [["policykit-1=126-2ubuntu0.1"], _opts]}] =
               :ets.tab2list(calls)

      drain_recollect_tasks()
    end

    test "an empty package list fails closed" do
      admin = Factory.create!(:admin)

      proposal =
        approved_proposal!(admin, "apply_host_updates", %{
          "server" => "server6",
          "packages" => []
        })

      assert {:ok, failed} = Executor.execute(proposal, admin)
      assert failed.status == :failed
      assert failed.outcome =~ "empty_package_list"

      drain_recollect_tasks()
    end
  end

  # --- B-1583: one approval, one execution ---------------------------------

  describe "dispatch concurrency (B-1583)" do
    test "the atomic claim flips approved → executing exactly once" do
      admin = Factory.create!(:admin)
      alert = create_alert!(admin)
      proposal = approved_proposal!(admin, "acknowledge_alert", %{"alert_id" => alert.id})

      claim = fn ->
        AgentActionProposal
        |> Ash.Query.filter(id == ^proposal.id and status == :approved)
        |> Ash.bulk_update(:claim_dispatch, %{}, authorize?: false, return_records?: true)
      end

      assert %Ash.BulkResult{status: :success, records: [claimed]} = claim.()
      assert claimed.status == :executing

      # The second claim matches zero rows — the approval is already consumed.
      assert %Ash.BulkResult{status: :success, records: []} = claim.()
    end

    test "two concurrent dispatches of one approval execute the action exactly once" do
      admin = Factory.create!(:admin)
      test_pid = self()

      # The single RPC of an apply dispatch blocks on a barrier, so dispatch B
      # is guaranteed to arrive while dispatch A is genuinely in flight.
      Application.put_env(:ops_center, :maintenance_fusebox_rpc_override, fn _node, module, function, _args, _timeout ->
        send(test_pid, {:rpc_entered, self()})

        receive do
          :release_rpc -> :ok
        after
          5_000 -> raise "test barrier never released"
        end

        send(test_pid, {:rpc_done, module, function})

        {:ok, %{snapshots: [], before: [], after: [], apt_output_tail: "done"}}
      end)

      Application.put_env(:ops_center, :maintenance_observe_override, fn ->
        host = %{
          server: "server6",
          status: :online,
          class: "build_hosts",
          collected_at: DateTime.utc_now(),
          kernel_stale: false,
          reboot_required: false,
          updates: %{
            "upgradable_count" => 2,
            "upgradable_security_count" => 1,
            "package_scan_age_s" => 60,
            "services_need_restart" => [],
            "config_review_pending" => []
          },
          sole_replica_projects: [],
          builds_in_flight: 0,
          runs_patroni: false
        }

        fleet = %{
          now: DateTime.utc_now(),
          patroni: %{reachable: true, divergent: false, members: []},
          peers: []
        }

        {[host], fleet}
      end)

      on_exit(fn ->
        Application.delete_env(:ops_center, :maintenance_fusebox_rpc_override)
        Application.delete_env(:ops_center, :maintenance_observe_override)
      end)

      proposal =
        approved_proposal!(admin, "apply_host_updates", %{
          "server" => "server6",
          "packages" => ["policykit-1=126-2ubuntu0.1"]
        })

      task_a = Task.async(fn -> Executor.execute(proposal, admin) end)
      assert_receive {:rpc_entered, rpc_pid}, 2_000

      # B arrives while A is in flight: refused, and the in-flight proposal is
      # NOT marked failed — the record stays with the dispatch that owns it.
      assert {:error, :dispatch_in_progress} = Executor.execute(proposal, admin)
      {:ok, mid} = AgentActionProposal.get(proposal.id, authorize?: false)
      assert mid.status == :executing

      send(rpc_pid, :release_rpc)
      assert {:ok, executed} = Task.await(task_a)
      assert executed.status == :executed

      # The action dialled the host exactly once.
      assert_received {:rpc_done, Fusebox.HostUpdates, :apply}
      refute_received {:rpc_entered, _}

      drain_recollect_tasks()
    end
  end

  defp approved_proposal!(admin, tool_name, tool_args, attrs \\ []) do
    attrs =
      Map.merge(
        %{
          proposed_action: "Execute #{tool_name}.",
          tool_name: tool_name,
          tool_args: tool_args
        },
        Map.new(attrs)
      )

    # B-4845: the approver must not be the author.
    {:ok, proposal} = Proposals.create(attrs, Factory.create!(:admin))
    {:ok, approved} = Proposals.approve(proposal, "operator approved low-risk action", admin)
    approved
  end

  defp create_alert!(admin) do
    {:ok, alert} =
      Alert.create(
        %{
          service_name: "executor-test-#{System.unique_integer([:positive])}",
          alert_type: :service_down,
          severity: :warning,
          status: :active,
          message: "executor test alert",
          first_failed_at: DateTime.utc_now(),
          metadata: %{}
        },
        actor: admin
      )

    alert
  end

  defp create_log_finding!(admin) do
    {:ok, finding} =
      LogFinding.create(
        %{
          rule_name: :repeated_identical_errors,
          scope_key: "executor-test",
          severity: :warning,
          message: "same error repeated",
          evidence: %{},
          stack_context: %{},
          metadata: %{}
        },
        actor: admin
      )

    finding
  end

  defp count_occurrences(string, pattern) do
    string
    |> String.split(pattern)
    |> length()
    |> Kernel.-(1)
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
end

defmodule OpsCenter.Agent.DispatchApprovedActionTest do
  @moduledoc """
  B-544 / OC-C: the gated `dispatch_approved_action` MCP primitive.

  Proves the four safety properties from consolidation §5:
    * an approved, allow-listed action dispatches + audits;
    * a forbidden/unknown action is refused;
    * an unapproved / stale / already-consumed approval is refused;
    * a reconciler-owned action is unreachable through this tool.
  """
  use OpsCenter.DataCase, async: false

  import Ecto.Query

  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.ActionDispatch
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Factory
  alias OpsCenter.Repo

  setup do
    use_noop_recollect_embedding()
    on_exit(&drain_recollect_tasks/0)

    # The human approver (admin) and the ops-agent MCP identity (deliberately a
    # NON-admin key — it must be able to dispatch without holding admin, which is
    # what keeps the reconciler-owned admin tools out of its reach).
    admin = Factory.create!(:admin)
    agent = Factory.create!(:user, %{agent_principal: true})

    %{admin: admin, agent: agent}
  end

  test "an approved allow-listed action dispatches and is audited", %{admin: admin, agent: agent} do
    alert = create_alert!(admin)

    proposal =
      approved_proposal!(admin, "acknowledge_alert", %{"alert_id" => alert.id, "minutes" => 10})

    assert {:ok, result} = dispatch(agent, proposal.id)
    assert result["status"] == "dispatched"
    assert result["action"] == "acknowledge_alert"
    assert result["outcome"] =~ "acknowledged alert"

    # Side effect actually happened.
    {:ok, updated_alert} = Alert.get(alert.id, actor: admin)
    assert updated_alert.status == :acknowledged

    # Audit: executed_by is the MCP (agent) identity; approval reference kept.
    {:ok, executed} = AgentActionProposal.get(proposal.id, actor: admin)
    assert executed.status == :executed
    assert executed.executed_by_email == to_string(agent.email)
    assert executed.approved_by_email == to_string(admin.email)
    assert executed.idempotency_key

    # Shows up in the dispatch-audit read surface.
    {:ok, dispatches} = AgentActionProposal.dispatches(actor: admin)
    assert Enum.any?(dispatches, &(&1.id == proposal.id))

    drain_recollect_tasks()
  end

  test "an approved reboot_wave gate is approval-only: an explicit no-op, never a refusal", %{
    admin: admin,
    agent: agent
  } do
    # 2026-11-24: /approvals approved the first real wave's gate, then called
    # dispatch and reported "dispatch was refused ... not on the dispatch allow-list".
    proposal = approved_proposal!(admin, "reboot_wave", %{"wave_id" => Ecto.UUID.generate()})

    assert {:ok, result} = dispatch(agent, proposal.id, "reboot_wave")
    assert result["status"] == "approval_only"
    assert result["outcome"] =~ "nothing to dispatch"
    assert result["outcome"] =~ "reboot wave now walks its hosts"

    # Nothing changed: the wave reads the :approved gate.
    {:ok, still} = AgentActionProposal.get(proposal.id, actor: admin)
    assert still.status == :approved

    drain_recollect_tasks()
  end

  test "an approval-only gate with a mismatched expected tool is still refused", %{
    admin: admin,
    agent: agent
  } do
    proposal = approved_proposal!(admin, "reboot_wave", %{})
    assert {:error, _} = dispatch(agent, proposal.id, "reboot_host")
    drain_recollect_tasks()
  end

  test "a second dispatch of an already-consumed approval is refused", %{
    admin: admin,
    agent: agent
  } do
    alert = create_alert!(admin)
    proposal = approved_proposal!(admin, "acknowledge_alert", %{"alert_id" => alert.id})

    assert {:ok, _} = dispatch(agent, proposal.id)
    assert {:error, error} = dispatch(agent, proposal.id)
    assert error_message(error) =~ "already consumed"

    drain_recollect_tasks()
  end

  test "an unapproved (draft) proposal is refused", %{agent: agent, admin: admin} do
    {:ok, proposal} =
      Proposals.create(
        %{proposed_action: "Ack the alert.", tool_name: "acknowledge_alert", tool_args: %{}},
        admin
      )

    assert proposal.status == :awaiting_approval
    assert {:error, error} = dispatch(agent, proposal.id)
    assert error_message(error) =~ "not an open :approved action"

    drain_recollect_tasks()
  end

  test "a stale approval is refused", %{admin: admin, agent: agent} do
    alert = create_alert!(admin)
    proposal = approved_proposal!(admin, "acknowledge_alert", %{"alert_id" => alert.id})
    stale_at = DateTime.shift(DateTime.utc_now(), hour: -25)

    {1, nil} =
      Repo.update_all(from(p in AgentActionProposal, where: p.id == ^proposal.id),
        set: [approved_at: stale_at]
      )

    assert {:error, error} = dispatch(agent, proposal.id)
    assert error_message(error) =~ "stale"

    drain_recollect_tasks()
  end

  test "an unknown / non-allow-listed tool is refused even if forced to :approved", %{
    admin: admin,
    agent: agent
  } do
    proposal = forced_approved_proposal!(admin, "active_deployments")

    assert {:error, error} = dispatch(agent, proposal.id)
    assert error_message(error) =~ "not on the dispatch allow-list"

    drain_recollect_tasks()
  end

  test "a reconciler-owned action is unreachable through this tool", %{admin: admin, agent: agent} do
    # Even a hand-forged, :approved, human-bound proposal for a reconciler-owned
    # action cannot dispatch — the allow-list is the last fence. (recycle_vm left
    # this list with B-1609: it rewrites no reconciler fact; VmRecycle fences it.)
    for tool <- ["repin_project", "pause_project", "set_secret"] do
      proposal = forced_approved_proposal!(admin, tool)
      assert {:error, error} = dispatch(agent, proposal.id)
      assert error_message(error) =~ "not on the dispatch allow-list"
    end

    drain_recollect_tasks()
  end

  test "a mismatched expected_tool is refused", %{admin: admin, agent: agent} do
    alert = create_alert!(admin)
    proposal = approved_proposal!(admin, "acknowledge_alert", %{"alert_id" => alert.id})

    assert {:error, error} = dispatch(agent, proposal.id, "extend_alert_ack")
    assert error_message(error) =~ "not extend_alert_ack"

    drain_recollect_tasks()
  end

  # --- helpers --------------------------------------------------------------

  defp dispatch(actor, proposal_id, expected_tool \\ nil) do
    args = %{proposal_id: proposal_id, expected_tool: expected_tool}

    ActionDispatch
    |> Ash.ActionInput.for_action(:dispatch, args)
    |> Ash.run_action(actor: actor)
  end

  defp approved_proposal!(admin, tool_name, tool_args) do
    {:ok, proposal} =
      Proposals.create(
        %{proposed_action: "Execute #{tool_name}.", tool_name: tool_name, tool_args: tool_args},
        # B-4845: the approver must not be the author.
        Factory.create!(:admin)
      )

    {:ok, approved} = Proposals.approve(proposal, "operator approved low-risk action", admin)
    approved
  end

  # A proposal a policy would never let you approve (destructive/unknown tools),
  # forced to :approved + human-bound directly in the DB — to prove the allow-list
  # (not just the approve action) is a hard fence at dispatch time.
  defp forced_approved_proposal!(admin, tool_name) do
    {:ok, proposal} =
      Proposals.create(
        %{proposed_action: "Do #{tool_name}.", tool_name: tool_name, tool_args: %{}},
        admin
      )

    {1, nil} =
      Repo.update_all(from(p in AgentActionProposal, where: p.id == ^proposal.id),
        set: [
          status: :approved,
          approved_by_user_id: admin.id,
          approved_by_email: to_string(admin.email),
          approval_reason: "forced for test",
          approved_at: DateTime.utc_now()
        ]
      )

    {:ok, forced} = AgentActionProposal.get(proposal.id, actor: admin)
    forced
  end

  defp create_alert!(admin) do
    {:ok, alert} =
      Alert.create(
        %{
          service_name: "dispatch-test-#{System.unique_integer([:positive])}",
          alert_type: :service_down,
          severity: :warning,
          status: :active,
          message: "dispatch test alert",
          first_failed_at: DateTime.utc_now(),
          metadata: %{}
        },
        actor: admin
      )

    alert
  end

  defp error_message(error), do: Exception.message(error)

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

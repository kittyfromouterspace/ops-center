defmodule OpsCenter.Agent.NoFixAckTest do
  @moduledoc """
  2026-10-03: a dependency advisory with no fix the coder can apply is muted for
  a week by policy, and nothing else gets that.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.NoFixAck
  alias OpsCenter.Domain.ActionDispatch
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Factory

  setup do
    use_noop_recollect_embedding()
    on_exit(&drain_recollect_tasks/0)
    prior = Application.get_env(:ops_center, :agent_auto_approve)
    Application.put_env(:ops_center, :agent_auto_approve, mode: :authoritative, tools: [])
    on_exit(fn -> Application.put_env(:ops_center, :agent_auto_approve, prior || []) end)
    %{agent: Factory.create!(:user, %{agent_principal: true})}
  end

  defp alert!(type, service) do
    Ash.Seed.seed!(Alert, %{
      service_name: service,
      alert_type: type,
      severity: :warning,
      status: :active,
      message: "test"
    })
  end

  defp propose(actor, args) do
    ActionProposalCreate
    |> Ash.ActionInput.for_action(:propose, %{
      trigger_type: "deps",
      trigger_id: "dep-no-fix-ack/#{System.unique_integer([:positive])}",
      proposed_action: "Acknowledge: no fix exists.",
      tool_name: "acknowledge_alert",
      tool_args: args
    })
    |> Ash.run_action(actor: actor)
  end

  defp dispatch(actor, id) do
    ActionDispatch
    |> Ash.ActionInput.for_action(:dispatch, %{proposal_id: id})
    |> Ash.run_action(actor: actor)
  end

  test "a tagged ack on a dep_vulnerable alert is policy-approved and lasts ~a week", %{
    agent: agent
  } do
    alert = alert!(:dep_vulnerable, "build_agent/cowlib@2.20.0")

    {:ok, result} =
      propose(agent, %{
        "alert_id" => alert.id,
        "reason_code" => "dep_no_fix",
        "minutes" => NoFixAck.max_minutes()
      })

    assert result["proposal_status"] == "approved"
    assert {:ok, _} = dispatch(agent, result["proposal_id"])

    {:ok, acked} = Alert.get(alert.id, authorize?: false)
    assert acked.status == :acknowledged
    assert DateTime.diff(acked.acknowledged_until, DateTime.utc_now(), :hour) >= 24 * 7 - 1
  end

  test "untagged, but triaged no_release by the ledger, is eligible (B-3464: facts over labels)" do
    # The alert carries the ledger's verdict in its metadata: the triage IS
    # the evidence, the tag was just the agent echoing it.
    dep =
      Ash.Seed.seed!(Alert, %{
        service_name: "blog/braces@3.0.3",
        alert_type: :dep_vulnerable,
        severity: :warning,
        status: :active,
        message: "test",
        metadata: %{"dep_fix_verdict" => "no_release"}
      })

    assert NoFixAck.eligible?("acknowledge_alert", %{"alert_id" => dep.id})
  end

  test "untagged, or on another alert type, it stays a human decision capped at 30 min" do
    dep = alert!(:dep_vulnerable, "blog/braces@3.0.3")
    other = alert!(:host_updates_pending, "server4")

    refute NoFixAck.eligible?("acknowledge_alert", %{"alert_id" => dep.id})

    refute NoFixAck.eligible?("acknowledge_alert", %{
             "alert_id" => other.id,
             "reason_code" => "dep_no_fix"
           })

    refute NoFixAck.eligible?("extend_alert_ack", %{
             "alert_id" => dep.id,
             "reason_code" => "dep_no_fix"
           })

    assert AutoApprove.decision("acknowledge_alert", %{
             "alert_id" => other.id,
             "reason_code" => "dep_no_fix"
           }) ==
             :no
  end

  test "off in the config, or with auto-approve off, nothing is approved" do
    dep = alert!(:dep_vulnerable, "blog/braces@3.0.3")
    args = %{"alert_id" => dep.id, "reason_code" => "dep_no_fix"}

    Application.put_env(:ops_center, :agent_auto_approve,
      mode: :authoritative,
      tools: [],
      ack_no_fix: false
    )

    assert AutoApprove.decision("acknowledge_alert", args) == :no

    Application.put_env(:ops_center, :agent_auto_approve, mode: :off, tools: [])
    assert AutoApprove.decision("acknowledge_alert", args) == :no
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

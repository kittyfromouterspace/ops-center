defmodule OpsCenter.Agent.StandingHumanAckTest do
  @moduledoc """
  2026-10-07: a standing, human-only alert (VNC re-login, a staged major) that
  has been open > 24 h is muted for a week by policy; nothing else gets that.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.StandingHumanAck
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

  defp alert!(type, service, hours_open) do
    Ash.Seed.seed!(Alert, %{
      service_name: service,
      alert_type: type,
      severity: :critical,
      status: :active,
      message: "test",
      first_failed_at: DateTime.shift(DateTime.utc_now(), hour: -hours_open)
    })
  end

  defp propose(actor, args) do
    ActionProposalCreate
    |> Ash.ActionInput.for_action(:propose, %{
      trigger_type: "alert",
      trigger_id: "standing-human-ack/#{System.unique_integer([:positive])}",
      proposed_action: "Acknowledge for a week: standing human work, digested weekly.",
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

  defp tagged(alert),
    do: %{"alert_id" => alert.id, "reason_code" => "standing_human", "minutes" => StandingHumanAck.max_minutes()}

  test "a tagged ack on a long-open major_version_available is policy-approved and lasts ~a week",
       %{agent: agent} do
    alert = alert!(:major_version_available, "postgresql/server1", 48)

    {:ok, result} = propose(agent, tagged(alert))
    assert result["proposal_status"] == "approved"
    assert {:ok, _} = dispatch(agent, result["proposal_id"])

    {:ok, acked} = Alert.get(alert.id, authorize?: false)
    assert acked.status == :acknowledged
    assert DateTime.diff(acked.acknowledged_until, DateTime.utc_now(), :hour) >= 24 * 7 - 1
  end

  test "a fresh alert (< 24 h) is never muted by policy" do
    refute StandingHumanAck.eligible?(
             "acknowledge_alert",
             tagged(alert!(:major_version_available, "postgresql/server2", 2))
           )
  end

  test "a type outside the allowlist (the security tier) is never muted by policy" do
    refute StandingHumanAck.eligible?(
             "acknowledge_alert",
             tagged(alert!(:host_unexpected_process, "server4", 72))
           )
  end

  test "untagged acks classify from the facts (B-3464): allowlisted type + long-open is eligible" do
    alert = alert!(:major_version_available, "server5/postgresql", 72)
    # The tag was the gate; the facts (allowlisted human-owned type, open >=
    # 24h, not deferred/looped) are the full policy — an untagged ack on the
    # same alert now classifies identically.
    assert StandingHumanAck.eligible?("acknowledge_alert", %{"alert_id" => alert.id})
  end

  # Same recollect isolation as NoFixAckTest (proposal creation remembers).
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

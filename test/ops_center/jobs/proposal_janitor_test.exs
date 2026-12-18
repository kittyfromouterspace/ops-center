defmodule OpsCenter.Jobs.ProposalJanitorTest do
  @moduledoc """
  B-3464: the daily janitor — policy-approves pending proposals the current
  rules graduate (retroactively), and rejects cards stale beyond 7 days.
  """
  use OpsCenter.DataCase, async: false

  import Ecto.Query

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.ProposalJanitor
  alias OpsCenter.Support.RecollectNoopEmbeddingProvider

  setup do
    Application.ensure_all_started(:coding_agent)
    use_noop_recollect_embedding()

    prior = Application.get_env(:ops_center, :agent_auto_approve)

    on_exit(fn -> Application.put_env(:ops_center, :agent_auto_approve, prior || []) end)

    agent = Factory.create!(:user, %{agent_principal: true})
    %{agent: agent}
  end

  # Same recollect isolation as NoFixAckTest (proposal creation remembers).
  defp drain_recollect_tasks(attempts \\ 5)
  defp drain_recollect_tasks(0), do: :ok

  defp drain_recollect_tasks(attempts) do
    _ = :sys.get_state(Recollect.TaskSupervisor)

    case Task.Supervisor.children(Recollect.TaskSupervisor) do
      [] -> :ok
      _ -> Process.sleep(50) && drain_recollect_tasks(attempts - 1)
    end
  end

  defp use_noop_recollect_embedding do
    original_embedding = Application.get_env(:recollect, :embedding, [])
    original_logger_level = Logger.level()

    Application.put_env(
      :recollect,
      :embedding,
      Keyword.put(original_embedding, :provider, RecollectNoopEmbeddingProvider)
    )

    Logger.configure(level: :error)

    on_exit(fn ->
      Application.put_env(:recollect, :embedding, original_embedding)
      Logger.configure(level: original_logger_level)
    end)
  end

  defp mode_off, do: Application.put_env(:ops_center, :agent_auto_approve, mode: :off, tools: [])

  defp mode_authoritative do
    Application.put_env(:ops_center, :agent_auto_approve,
      mode: :authoritative,
      tools: [],
      ack_no_fix: true,
      standing_human_ack: true
    )
  end

  defp alert!(type, service, metadata \\ %{}) do
    Ash.Seed.seed!(Alert, %{
      service_name: service,
      alert_type: type,
      severity: :warning,
      status: :active,
      message: "test",
      metadata: metadata
    })
  end

  defp propose(agent, alert_id) do
    ActionProposalCreate
    |> Ash.ActionInput.for_action(:propose, %{
      trigger_type: "deps",
      trigger_id: "janitor-ack/#{System.unique_integer([:positive])}",
      proposed_action: "Acknowledge: no fix exists.",
      tool_name: "acknowledge_alert",
      tool_args: %{"alert_id" => alert_id}
    })
    |> Ash.run_action(actor: agent)
  end

  defp seed_awaiting!(tool, days_old) do
    proposal =
      Ash.Seed.seed!(AgentActionProposal, %{
        status: :awaiting_approval,
        trigger_type: "maintenance",
        trigger_id: "janitor-stale/#{System.unique_integer([:positive])}",
        proposed_action: "A stale maintenance card nobody actioned.",
        tool_name: tool,
        tool_args: %{},
        risk_level: :guarded,
        author: "sre-test@example.org"
      })

    cutoff = DateTime.shift(DateTime.utc_now(), day: -(days_old + 1))

    OpsCenter.Repo.update_all(
      from(p in AgentActionProposal, where: p.id == ^proposal.id),
      set: [inserted_at: cutoff]
    )

    proposal
  end

  test "the policy pass retroactively graduates a card created while the rules were off (B-3464)" do
    # Create the card while graduation is OFF: it lands awaiting_approval —
    # exactly the shape of the live cards created before the rules were
    # enabled. Flip to authoritative; the janitor applies the current rules
    # retroactively to the pending card.
    mode_off()

    alert = alert!(:dep_vulnerable, "blog/braces@3.0.3", %{"dep_fix_verdict" => "no_release"})
    actor = Factory.create!(:user, %{agent_principal: true})

    assert {:ok, result} = propose(actor, alert.id)
    proposal_id = result["proposal_id"]
    {:ok, pending} = Ash.get(AgentActionProposal, proposal_id, authorize?: false)
    assert pending.status == :awaiting_approval

    mode_authoritative()

    assert :ok = ProposalJanitor.perform(%Oban.Job{})

    {:ok, graduated} = Ash.get(AgentActionProposal, proposal_id, authorize?: false)
    assert graduated.status == :approved
    assert AutoApprove.policy_approved?(graduated)
  end

  test "the stale pass rejects cards older than the window" do
    stale = seed_awaiting!("reboot_wave", 9)

    assert :ok = ProposalJanitor.perform(%Oban.Job{})

    {:ok, rejected} = Ash.get(AgentActionProposal, stale.id, authorize?: false)
    assert rejected.status == :rejected
    assert rejected.approval_reason =~ "stale"
  end

  test "a fresh non-matching proposal is left untouched" do
    fresh = seed_awaiting!("reboot_wave", 0)

    assert :ok = ProposalJanitor.perform(%Oban.Job{})

    {:ok, still_pending} = Ash.get(AgentActionProposal, fresh.id, authorize?: false)
    assert still_pending.status == :awaiting_approval
  end
end

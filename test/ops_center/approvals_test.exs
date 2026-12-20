defmodule OpsCenter.ApprovalsTest do
  @moduledoc """
  B-5057: the context behind core's approvals screen. Decisions go through
  the proposal's own actions and `ActionDispatch :dispatch`, with the human
  as actor.
  """
  use OpsCenter.DataCase

  alias OpsCenter.Approvals
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Factory

  defp propose!(attrs) do
    agent = %{
      platform_role: :mission_user,
      agent_principal: true,
      id: Ash.UUID.generate(),
      email: "ops-agent@example.org"
    }

    alert = Map.get_lazy(attrs, :alert, fn -> Factory.create!(:alert) end)

    {:ok, created} =
      ActionProposalCreate
      |> Ash.ActionInput.for_action(
        :propose,
        %{
          trigger_type: Map.get(attrs, :trigger_type, "alert"),
          trigger_id: Map.get(attrs, :trigger_id, alert.id),
          proposed_action: "acknowledge it",
          tool_name: "acknowledge_alert",
          tool_args: %{"alert_id" => alert.id}
        },
        actor: agent
      )
      |> Ash.run_action()

    {:ok, proposal} = AgentActionProposal.get(created["proposal_id"], authorize?: false)
    proposal
  end

  setup do
    %{admin: Factory.create!(:admin)}
  end

  # A card goes moot when its alert resolves after the proposal was raised
  # (a proposal against an already-resolved alert is refused at authoring).
  defp resolve!(alert), do: alert |> Ash.Changeset.for_update(:resolve, %{}) |> Ash.update!(authorize?: false)

  describe "moot/1" do
    test "an alert-triggered proposal whose alert resolved is moot" do
      gone = Factory.create!(:alert)
      moot = propose!(%{alert: gone})
      live = propose!(%{alert: Factory.create!(:alert)})
      resolved = resolve!(gone)

      assert Approvals.moot([moot, live]) == %{moot.id => resolved.resolved_at}
    end

    test "the host-updates trigger format names its alert" do
      gone = Factory.create!(:alert)

      p =
        propose!(%{
          alert: Factory.create!(:alert),
          trigger_id: "host-updates/host-a/dry-run/alert-#{gone.id}"
        })

      resolve!(gone)

      assert Map.keys(Approvals.moot([p])) == [p.id]
    end

    test "proposals without an alert trigger are never moot" do
      p = propose!(%{trigger_type: "log_finding", trigger_id: "finding-1"})
      assert Approvals.moot([p]) == %{}
    end
  end

  describe "decisions" do
    test "approve needs a reason and stamps the human", %{admin: admin} do
      p = propose!(%{})

      assert {:error, "a reason is required"} = Approvals.approve(p.id, "  ", admin)
      assert {:ok, approved} = Approvals.approve(p.id, "checked the alert", admin)
      assert approved.status == :approved
      assert approved.approved_by_email == to_string(admin.email)
    end

    test "approve and dispatch runs the allow-listed action", %{admin: admin} do
      alert = Factory.create!(:alert)
      p = propose!(%{alert: alert})

      assert {:ok, %{"status" => "dispatched"}} =
               Approvals.approve_and_dispatch(p.id, "known noise", admin)

      {:ok, done} = AgentActionProposal.get(p.id, authorize?: false)
      assert done.status == :executed
      assert done.approved_by_email == to_string(admin.email)

      assert Approvals.pending(admin) == []
      assert Approvals.approved_undispatched(admin) == []
    end

    test "an approved proposal waits in its own list until dispatched", %{admin: admin} do
      p = propose!(%{})
      {:ok, _} = Approvals.approve(p.id, "ok", admin)

      assert [%{id: id}] = Approvals.approved_undispatched(admin)
      assert id == p.id
      assert {:ok, %{"status" => "dispatched"}} = Approvals.dispatch(p.id, admin)
      assert Approvals.approved_undispatched(admin) == []
    end

    test "reject needs a reason", %{admin: admin} do
      p = propose!(%{})
      assert {:error, "a reason is required"} = Approvals.reject(p.id, "", admin)
      assert {:ok, %{status: :rejected}} = Approvals.reject(p.id, "not needed", admin)
    end

    test "a member cannot decide" do
      p = propose!(%{})
      member = Factory.create!(:user)
      assert {:error, _} = Approvals.approve(p.id, "ok", member)
    end
  end
end

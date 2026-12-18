defmodule OpsCenter.Domain.ActionProposalReadbackTest do
  @moduledoc """
  B-805: `create_action_proposal` was write-only. An agent authored a proposal,
  got `awaiting_approval`, and had no way to observe the human's decision — the
  one thing `dispatch_approved_action` requires it to know. The only read-back
  was re-calling the WRITE tool and reading `proposal_status` off its dedup
  response.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Resource.Info
  alias OpsCenter.Agent.Policy
  alias OpsCenter.Domain.AgentActionProposal

  # The ops agent's key is deliberately NOT admin — that is the whole reason an
  # admin-only read left the loop unobservable.
  defp agent_key(id), do: %{platform_role: :mission_user, agent_principal: true, id: id, email: "ops-agent@example.org"}

  defp propose!(actor, opts \\ []) do
    OpsCenter.Domain.ActionProposalCreate
    |> Ash.ActionInput.for_action(
      :propose,
      %{
        trigger_type: "alert",
        trigger_id: Keyword.get(opts, :trigger_id, "alert-1"),
        proposed_action: "acknowledge it",
        tool_name: Keyword.get(opts, :tool_name, "acknowledge_alert"),
        tool_args: %{"alert_id" => OpsCenter.Factory.create!(:alert).id}
      },
      actor: actor
    )
    |> Ash.run_action()
  end

  setup do
    %{agent: agent_key(Ash.UUID.generate()), other: agent_key(Ash.UUID.generate())}
  end

  describe "an author can read its own proposals" do
    test "without being an admin", %{agent: agent} do
      {:ok, created} = propose!(agent)

      {:ok, [proposal]} = AgentActionProposal.visible(%{}, actor: agent)

      assert proposal.id == created["proposal_id"]
      assert to_string(proposal.status) == created["proposal_status"]
    end

    test "and sees the approval when a human grants it — the transition dispatch needs", %{
      agent: agent
    } do
      {:ok, created} = propose!(agent)

      {:ok, [awaiting]} = AgentActionProposal.visible(%{status: :awaiting_approval}, actor: agent)
      assert awaiting.id == created["proposal_id"]

      # A human approves through the operator surface. Must be a real user row —
      # `approved_by_user_id` carries a foreign key.
      admin = OpsCenter.Factory.create!(:admin)
      {:ok, proposal} = AgentActionProposal.get(created["proposal_id"], actor: admin)
      {:ok, _} = AgentActionProposal.approve(proposal, "looks right", actor: admin)

      # The agent can now SEE it, rather than discovering it by calling a write
      # tool or blindly attempting a dispatch.
      assert {:ok, [approved]} = AgentActionProposal.visible(%{status: :approved}, actor: agent)
      assert approved.id == created["proposal_id"]
    end
  end

  describe "scoping" do
    test "a caller cannot see another caller's proposals", %{agent: agent, other: other} do
      {:ok, _} = propose!(agent)

      assert {:ok, []} = AgentActionProposal.visible(%{}, actor: other)
    end

    test "an admin sees everything", %{agent: agent} do
      {:ok, _} = propose!(agent)
      admin = %{platform_role: :admin, id: Ash.UUID.generate(), email: "operator@example.org"}

      assert {:ok, [_]} = AgentActionProposal.visible(%{}, actor: admin)
    end

    test "an unauthenticated caller gets nothing" do
      assert {:error, _} = AgentActionProposal.visible(%{}, actor: nil)
    end
  end

  describe "the status facet" do
    test "narrows to one status", %{agent: agent} do
      # A forbidden tool is classified :rejected, a guarded one :awaiting_approval.
      {:ok, _} = propose!(agent, trigger_id: "a", tool_name: "acknowledge_alert")
      {:ok, _} = propose!(agent, trigger_id: "b", tool_name: "deploy")

      {:ok, awaiting} = AgentActionProposal.visible(%{status: :awaiting_approval}, actor: agent)
      {:ok, rejected} = AgentActionProposal.visible(%{status: :rejected}, actor: agent)

      assert length(awaiting) == 1
      assert length(rejected) == 1
      assert {:ok, both} = AgentActionProposal.visible(%{}, actor: agent)
      assert length(both) == 2
    end

    test "the facet cannot drift from the attribute's allowed statuses" do
      action = Info.action(AgentActionProposal, :visible)
      facet = Enum.find(action.arguments, &(&1.name == :status))
      attribute = Info.attribute(AgentActionProposal, :status)

      assert facet.constraints[:one_of] == attribute.constraints[:one_of]
    end
  end

  describe "MCP exposure" do
    test "is a read-only observation tool" do
      assert :list_action_proposals in Policy.read_only_mcp_tools()
      assert Policy.classify_mcp_tool(:list_action_proposals) == :observe
      assert :list_action_proposals in Policy.mcp_exposed_tools()
    end
  end
end

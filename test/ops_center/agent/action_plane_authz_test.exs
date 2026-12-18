defmodule OpsCenter.Agent.ActionPlaneAuthzTest do
  @moduledoc """
  B-4845: who may drive the agent action plane.

    * Proposal create (`create_action_proposal`) and dispatch
      (`dispatch_approved_action`) used to admit any authenticated key, and
      both run privileged inside. Policy auto-approval (dry runs, replayed
      applies, allowlisted acks) means a proposal can execute without a human,
      so reaching these actions must need an admin or a flagged agent
      principal — not any :user / :mission_user key.
    * A human approval must come from someone other than the author.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.ActionDispatch
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Factory

  @observe %{
    trigger_type: "manual",
    proposed_action: "Look at deployment status.",
    tool_name: "deployment_status"
  }

  defp propose(actor) do
    ActionProposalCreate
    |> Ash.ActionInput.for_action(:propose, @observe)
    |> Ash.run_action(actor: actor)
  end

  defp dispatch(actor) do
    ActionDispatch
    |> Ash.ActionInput.for_action(:dispatch, %{proposal_id: Ecto.UUID.generate()})
    |> Ash.run_action(actor: actor)
  end

  describe "create / dispatch reach" do
    test "a plain :user key cannot author or dispatch" do
      user = Factory.create!(:user)
      assert {:error, %Forbidden{}} = propose(user)
      assert {:error, %Forbidden{}} = dispatch(user)
    end

    test "a :mission_user key cannot author or dispatch" do
      user = %OpsCenter.Accounts.User{
        id: Ecto.UUID.generate(),
        platform_role: :mission_user,
        status: :active
      }

      assert {:error, %Forbidden{}} = propose(user)
      assert {:error, %Forbidden{}} = dispatch(user)
    end

    test "a flagged agent principal (non-admin) can author" do
      agent = Factory.create!(:user, %{agent_principal: true})
      assert {:ok, %{"status" => "ok"}} = propose(agent)
      refute match?({:error, %Forbidden{}}, dispatch(agent))
    end

    test "an admin can author" do
      assert {:ok, %{"status" => "ok"}} = propose(Factory.create!(:admin))
    end
  end

  describe "approval" do
    defp guarded_proposal(author) do
      alert = Factory.create!(:alert)

      {:ok, proposal} =
        Proposals.create(
          %{
            proposed_action: "Acknowledge the alert.",
            tool_name: "acknowledge_alert",
            tool_args: %{"alert_id" => alert.id, "minutes" => 10}
          },
          author
        )

      proposal
    end

    test "the author cannot approve their own proposal" do
      admin = Factory.create!(:admin)
      proposal = guarded_proposal(admin)

      assert {:error, error} = Proposals.approve(proposal, "looks fine", admin)
      assert Exception.message(error) =~ "author"
    end

    test "a different admin can approve it" do
      proposal = guarded_proposal(Factory.create!(:admin))

      assert {:ok, %{status: :approved}} =
               Proposals.approve(proposal, "looks fine", Factory.create!(:admin))
    end
  end
end

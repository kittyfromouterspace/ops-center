defmodule OpsCenter.Agent.CreateActionProposalTest do
  @moduledoc """
  B-545 / create-side: the `create_action_proposal` MCP primitive — the mirror of
  `dispatch_approved_action` (consolidation §5).

  Proves the safety properties:
    * a guarded action is authored as :awaiting_approval (never :approved);
    * a read-only observation is authored as a :draft;
    * a forbidden / reconciler-owned / unknown tool_name is authored as :rejected;
    * dedup returns the SAME proposal on a repeat run, not a duplicate;
    * the author is attributed to the (non-admin) MCP identity.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Factory

  setup do
    # The ops-agent MCP identity is deliberately a NON-admin key — it must be able
    # to author a proposal without holding admin on the AgentActionProposal
    # resource (whose create policy is admin-only for the human /agent flow).
    agent = Factory.create!(:user, %{agent_principal: true})
    admin = Factory.create!(:admin)
    %{agent: agent, admin: admin}
  end

  test "a guarded action is authored awaiting approval, attributed, never approved", %{
    agent: agent,
    admin: admin
  } do
    alert = Factory.create!(:alert)

    assert {:ok, result} =
             propose(agent, %{
               trigger_type: "alert",
               trigger_id: "alert-123",
               diagnosis: "service is flapping",
               proposed_action: "Acknowledge the alert for 10 minutes.",
               tool_name: "acknowledge_alert",
               tool_args: %{"alert_id" => alert.id, "minutes" => 10}
             })

    assert result["status"] == "ok"
    assert result["proposal_status"] == "awaiting_approval"
    assert result["risk_level"] == "guarded"
    assert result["policy_result"]["approval_required"] == true
    assert result["deduplicated"] == false
    refute result["proposal_status"] == "approved"

    # Attribution: the non-admin MCP identity is the author.
    assert result["created_by"] == to_string(agent.email)

    {:ok, proposal} = AgentActionProposal.get(result["proposal_id"], actor: admin)
    assert proposal.status == :awaiting_approval
    assert proposal.risk_level == :guarded
    assert proposal.created_by_user_id == agent.id
    assert proposal.created_by_email == to_string(agent.email)
    assert proposal.tool_args == %{"alert_id" => alert.id, "minutes" => 10}
  end

  test "a read-only observation is authored as a draft", %{agent: agent} do
    assert {:ok, result} =
             propose(agent, %{
               trigger_type: "manual",
               proposed_action: "Look at deployment status.",
               tool_name: "deployment_status"
             })

    assert result["proposal_status"] == "draft"
    assert result["risk_level"] == "observe"
    assert result["policy_result"]["approval_required"] == false
  end

  test "a forbidden tool_name is authored as :rejected, never approved", %{agent: agent} do
    assert {:ok, result} =
             propose(agent, %{
               trigger_type: "manual",
               proposed_action: "Push straight to prod.",
               tool_name: "git_push"
             })

    assert result["proposal_status"] == "rejected"
    assert result["risk_level"] == "destructive"
    refute result["proposal_status"] == "approved"
  end

  # B-1609: recycle_vm left this list deliberately. It changes no fact the
  # reconciler converges toward (desired version, pause, secrets, project shape)
  # — it stops one VM and the reconciler recreates it at the SAME desired_version,
  # the P8 operator escape hatch behind a human approval and VmRecycle's fences.
  # Everything that rewrites reconciler facts stays rejected.
  test "a reconciler-owned tool_name is authored as :rejected", %{agent: agent} do
    for tool <- ["repin_project", "pause_project", "set_secret", "create_project"] do
      assert {:ok, result} =
               propose(agent, %{
                 trigger_type: "manual",
                 trigger_id: "recon-#{tool}",
                 proposed_action: "Do #{tool}.",
                 tool_name: tool
               })

      assert result["proposal_status"] == "rejected",
             "expected #{tool} to be rejected, got #{result["proposal_status"]}"

      refute result["proposal_status"] == "approved"
    end
  end

  test "an unknown tool_name is authored as :rejected", %{agent: agent} do
    assert {:ok, result} =
             propose(agent, %{
               trigger_type: "manual",
               proposed_action: "Do a brand new thing.",
               tool_name: "totally_made_up_tool"
             })

    assert result["proposal_status"] == "rejected"
  end

  test "a repeat run for the same trigger returns the same proposal (dedup)", %{
    agent: agent,
    admin: admin
  } do
    args = %{
      trigger_type: "alert",
      trigger_id: "alert-dedup-1",
      proposed_action: "Acknowledge the alert.",
      tool_name: "acknowledge_alert",
      tool_args: %{"alert_id" => Factory.create!(:alert).id}
    }

    assert {:ok, first} = propose(agent, args)
    assert first["deduplicated"] == false

    assert {:ok, second} = propose(agent, args)
    assert second["deduplicated"] == true
    assert second["proposal_id"] == first["proposal_id"]

    # Exactly one row exists for this trigger.
    {:ok, all} = AgentActionProposal.list(actor: admin)
    matching = Enum.filter(all, &(&1.trigger_id == "alert-dedup-1"))
    assert length(matching) == 1
  end

  test "manual proposals without a trigger_id do not dedup", %{agent: agent} do
    args = %{
      trigger_type: "manual",
      proposed_action: "Acknowledge something.",
      tool_name: "acknowledge_alert",
      tool_args: %{"alert_id" => Factory.create!(:alert).id}
    }

    assert {:ok, first} = propose(agent, args)
    assert {:ok, second} = propose(agent, args)

    assert first["deduplicated"] == false
    assert second["deduplicated"] == false
    refute second["proposal_id"] == first["proposal_id"]
  end

  # B-805 deliberately moved this boundary: an author may now read the proposals
  # it wrote, because otherwise the propose → approve → dispatch loop was
  # unobservable from the side that has to act on it. What must NOT change is
  # that a non-admin key cannot read anybody ELSE's proposals — so that is what
  # is asserted now, rather than the blanket refusal it replaced.
  test "a non-admin key can read its OWN proposal but not another key's", %{agent: agent} do
    {:ok, result} =
      propose(agent, %{
        trigger_type: "alert",
        trigger_id: "alert-perm",
        proposed_action: "Acknowledge the alert.",
        tool_name: "acknowledge_alert",
        tool_args: %{"alert_id" => Factory.create!(:alert).id}
      })

    # Its own: visible (B-805).
    assert {:ok, _} = AgentActionProposal.get(result["proposal_id"], actor: agent)

    # Somebody else's: not visible, and not enumerable either.
    other = %{platform_role: :mission_user, id: Ash.UUID.generate(), email: "other@example.org"}
    assert {:error, _} = AgentActionProposal.get(result["proposal_id"], actor: other)
    assert {:ok, []} = AgentActionProposal.visible(%{}, actor: other)
  end

  describe "authoring-time argument check (2026-10-03, B-1683)" do
    test "a proposal missing a required tool_arg is refused, naming what it needs", %{
      agent: agent
    } do
      assert {:error, error} =
               propose(agent, %{
                 trigger_type: "alert",
                 trigger_id: "srv6-dry",
                 proposed_action: "dry run",
                 tool_name: "apply_host_updates",
                 tool_args: %{"server" => "server6", "note" => "simulate-only"}
               })

      message = Exception.message(error)
      assert message =~ "server, packages"
      assert message =~ "missing: packages"
      assert {:ok, []} = AgentActionProposal.visible(%{}, actor: agent)
    end

    test "`host` is accepted for `server` (the B-1683 slip)", %{agent: agent} do
      assert {:ok, result} =
               propose(agent, %{
                 trigger_type: "alert",
                 trigger_id: "srv6-unit",
                 proposed_action: "restart unattended-upgrades",
                 tool_name: "restart_host_unit",
                 tool_args: %{"host" => "server6", "unit" => "unattended-upgrades.service"}
               })

      {:ok, proposal} = AgentActionProposal.get(result["proposal_id"], actor: agent)

      assert proposal.tool_args == %{
               "server" => "server6",
               "unit" => "unattended-upgrades.service"
             }
    end
  end

  defp propose(actor, args) do
    ActionProposalCreate
    |> Ash.ActionInput.for_action(:propose, args)
    |> Ash.run_action(actor: actor)
  end
end

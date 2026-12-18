defmodule OpsCenter.Agent.ProposalsTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Factory

  test "creates guarded proposals awaiting approval with memory references" do
    admin = Factory.create!(:admin)

    {:ok, proposal} =
      Proposals.create(
        %{
          trigger_type: "log_finding",
          trigger_id: "finding-1",
          scope_key: "project:web",
          diagnosis: "Server needs maintenance.",
          proposed_action: "Drain the server for maintenance.",
          tool_name: :drain_server,
          tool_args: %{server: "server4"},
          memory_refs: [%{"source_id" => "ops-learning:firecracker"}]
        },
        admin
      )

    assert proposal.status == :awaiting_approval
    assert proposal.risk_level == :guarded
    assert proposal.policy_result["approval_required"] == true
    assert proposal.memory_refs == [%{"source_id" => "ops-learning:firecracker"}]
  end

  test "approves guarded proposals with an admin reason" do
    admin = Factory.create!(:admin)

    {:ok, proposal} =
      Proposals.create(
        %{
          proposed_action: "Resolve alert after confirmed recovery.",
          tool_name: "resolve_alert"
        },
        # B-4845: the approver must not be the author.
        Factory.create!(:admin)
      )

    {:ok, approved} = Proposals.approve(proposal, "confirmed by operator", admin)

    assert approved.status == :approved
    assert approved.approval_reason == "confirmed by operator"
    assert approved.approved_by_user_id == admin.id
    assert approved.approved_by_email == to_string(admin.email)
    assert approved.approved_at
    refute approved.executed_at
  end

  test "rejects approval without a reason" do
    admin = Factory.create!(:admin)

    {:ok, proposal} =
      Proposals.create(
        %{
          proposed_action: "Drain server for maintenance.",
          tool_name: "drain_server"
        },
        admin
      )

    assert {:error, _error} = Proposals.approve(proposal, " ", admin)
  end

  test "rejects approval from non-admin actors" do
    admin = Factory.create!(:admin)
    user = Factory.create!(:user)

    {:ok, proposal} =
      Proposals.create(
        %{
          proposed_action: "Drain a server for maintenance.",
          tool_name: "drain_server"
        },
        admin
      )

    assert {:error, _error} = Proposals.approve(proposal, "reviewed by non-admin", user)
  end

  test "forbidden proposals are stored as rejected and cannot be approved" do
    admin = Factory.create!(:admin)

    {:ok, proposal} =
      Proposals.create(
        %{
          proposed_action: "Push directly to production.",
          tool_name: "git_push"
        },
        admin
      )

    assert proposal.status == :rejected
    assert proposal.risk_level == :destructive
    assert proposal.policy_result["approval_required"] == false
    assert {:error, _error} = Proposals.approve(proposal, "I know what I am doing", admin)
  end

  test "read-only observation proposals stay drafts and are not approvable" do
    admin = Factory.create!(:admin)

    {:ok, proposal} =
      Proposals.create(
        %{
          proposed_action: "Inspect deployment status.",
          tool_name: "deployment_status"
        },
        admin
      )

    assert proposal.status == :draft
    assert proposal.risk_level == :observe
    assert {:error, _error} = Proposals.approve(proposal, "not needed", admin)
  end
end

defmodule OpsCenterWeb.McpActionProposalE2ETest do
  @moduledoc """
  End-to-end through the real MCP server (B-1570): the human decision on an
  AgentActionProposal — `approve_action_proposal` / `reject_action_proposal` —
  over `POST /mcp`. The approval surface is the coding-agent service dashboard's
  /approvals page; these two tools are the only remaining path from
  `awaiting_approval` to a decision (/agent retired with B-1169, the XMPP
  bridge with B-1063).

  Proves the separation the whole loop exists for: the (deliberately
  non-admin) agent key can AUTHOR a proposal but can never APPROVE one — only
  an admin key can — and the decision is attributed and readable back over
  MCP.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Factory

  defp api_key_for(user, minter) do
    {:ok, key} = ApiKey.create(user.id, %{label: "test"}, actor: minter)
    key.__metadata__.plaintext_api_key
  end

  defp mcp_call(conn, key, tool, args) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => tool, "arguments" => args}
      })

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer #{key}")
    |> post("/mcp", body)
  end

  defp payload(conn), do: Jason.decode!(conn.resp_body)

  # A failure surfaces two ways: a tool-level `result.isError` (the action ran
  # and refused), or a JSON-RPC `error` — AshAi HIDES tools the actor's policy
  # forbids, so a non-admin calling an admin-gated tool gets "Tool not found"
  # at the protocol level rather than a Forbidden inside the result. Both are
  # failures for these tests; the security assertion is always on the record.
  defp tool_error?(conn) do
    p = payload(conn)
    p["error"] != nil or get_in(p, ["result", "isError"]) == true
  end

  defp tool_result(conn) do
    refute tool_error?(conn), "MCP tool returned an error: #{conn.resp_body}"

    conn
    |> payload()
    |> get_in(["result", "content"])
    |> List.wrap()
    |> Enum.map_join(& &1["text"])
    |> Jason.decode!()
  end

  # The agent half of the loop, over MCP with the non-admin key: author a
  # guarded proposal (acknowledge_alert) that lands awaiting_approval.
  defp propose_over_mcp(conn, agent_key, trigger_id) do
    conn
    |> mcp_call(agent_key, "create_action_proposal", %{
      "input" => %{
        "trigger_type" => "alert",
        "trigger_id" => trigger_id,
        "diagnosis" => "e2e: a bounded ack fits",
        "proposed_action" => "acknowledge the alert while a human looks",
        "tool_name" => "acknowledge_alert",
        "tool_args" => %{"alert_id" => Factory.create!(:alert).id}
      }
    })
    |> tool_result()
  end

  setup do
    admin = Factory.create!(:admin)
    agent = Factory.create!(:user, %{agent_principal: true})

    %{
      admin: admin,
      admin_key: api_key_for(admin, admin),
      agent: agent,
      agent_key: api_key_for(agent, admin)
    }
  end

  test "an admin approves over MCP; the decision is attributed and visible", %{
    conn: conn,
    admin: admin,
    admin_key: admin_key,
    agent_key: agent_key
  } do
    proposal = propose_over_mcp(conn, agent_key, "alert-approve-1")
    assert proposal["proposal_status"] == "awaiting_approval"

    # NB: keep `conn` pristine — a sent conn cannot be re-used for another
    # request, so capture each response under its own name.
    approve_conn =
      mcp_call(conn, admin_key, "approve_action_proposal", %{
        "id" => proposal["proposal_id"],
        "input" => %{"approval_reason" => "e2e: approved by the dashboard operator"}
      })

    refute tool_error?(approve_conn), "approve returned an error: #{approve_conn.resp_body}"

    {:ok, approved} = AgentActionProposal.get(proposal["proposal_id"], authorize?: false)
    assert approved.status == :approved
    assert approved.approved_by_user_id == admin.id
    assert approved.approved_by_email == to_string(admin.email)
    assert approved.approved_at

    # The loop's read side sees the decision (the agent polls this; the
    # dashboard renders it).
    listed =
      conn
      |> mcp_call(admin_key, "list_action_proposals", %{"input" => %{"status" => "approved"}})
      |> tool_result()

    assert Enum.any?(listed, &(&1["id"] == proposal["proposal_id"]))
  end

  test "the non-admin agent key can NEVER approve — the proposal stays awaiting", %{
    conn: conn,
    admin: admin,
    agent_key: agent_key
  } do
    proposal = propose_over_mcp(conn, agent_key, "alert-self-approve-1")

    self_approve_conn =
      mcp_call(conn, agent_key, "approve_action_proposal", %{
        "id" => proposal["proposal_id"],
        "input" => %{"approval_reason" => "the agent approving itself"}
      })

    assert tool_error?(self_approve_conn)

    {:ok, unchanged} = AgentActionProposal.get(proposal["proposal_id"], actor: admin)
    assert unchanged.status == :awaiting_approval
    assert unchanged.approved_by_user_id == nil
  end

  test "a blank approval reason is refused over MCP", %{
    conn: conn,
    admin_key: admin_key,
    agent_key: agent_key
  } do
    proposal = propose_over_mcp(conn, agent_key, "alert-blank-reason-1")

    blank_conn =
      mcp_call(conn, admin_key, "approve_action_proposal", %{
        "id" => proposal["proposal_id"],
        "input" => %{"approval_reason" => "   "}
      })

    assert tool_error?(blank_conn)
  end

  test "an admin rejects over MCP with a recorded rationale", %{
    conn: conn,
    admin: admin,
    admin_key: admin_key,
    agent_key: agent_key
  } do
    proposal = propose_over_mcp(conn, agent_key, "alert-reject-1")
    assert proposal["proposal_status"] == "awaiting_approval"

    reject_conn =
      mcp_call(conn, admin_key, "reject_action_proposal", %{
        "id" => proposal["proposal_id"],
        "input" => %{"approval_reason" => "e2e: wrong remedy — the alert needs a fix, not a mute"}
      })

    refute tool_error?(reject_conn), "reject returned an error: #{reject_conn.resp_body}"

    {:ok, rejected} = AgentActionProposal.get(proposal["proposal_id"], authorize?: false)
    assert rejected.status == :rejected
    assert rejected.approval_reason =~ "wrong remedy"
    assert rejected.approved_by_user_id == admin.id
  end
end

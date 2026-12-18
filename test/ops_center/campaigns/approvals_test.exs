defmodule OpsCenter.Campaigns.ApprovalsTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Campaigns
  alias OpsCenter.Campaigns.Approvals
  alias OpsCenter.Domain.CampaignActivity
  alias OpsCenter.Domain.CampaignEvent
  alias OpsCenter.Factory
  alias OpsCenter.Integrations.CodingAgent, as: Client

  defp campaign(session_id) do
    {:ok, campaign} =
      Campaigns.create_campaign(
        Factory.build(:campaign, %{
          session_id: session_id,
          slug: "approval-#{System.unique_integer([:positive])}"
        })
      )

    campaign
  end

  test "the payload digest is canonical and sensitive to content" do
    assert Approvals.payload_digest(%{"b" => 2, "a" => 1}) ==
             Approvals.payload_digest(%{a: 1, b: 2})

    refute Approvals.payload_digest(%{a: 1}) == Approvals.payload_digest(%{a: 2})
  end

  test "summarize reads pending cards and decided history" do
    campaign = campaign("approval-sess-1")
    card = %{"session_id" => "approval-sess-1", "approval_id" => "appr-1", "preview" => "publish"}

    assert %{state: :pending, approval_id: "appr-1"} =
             Approvals.summarize(campaign, [card], [])

    decided = %{
      "session_id" => "approval-sess-1",
      "decision" => "approved",
      "actor" => "owner@example.test"
    }

    assert %{state: :approved, decision: "approved", actor: "owner@example.test"} =
             Approvals.summarize(campaign, [], [decided])

    assert %{state: :none} = Approvals.summarize(campaign, [], [])
  end

  test "bind requires a human and an exact payload hash" do
    campaign = campaign("approval-sess-2")
    payload = %{tool: "publish", text: "hello"}
    digest = Approvals.payload_digest(payload)

    assert {:error, :human_approval_required} =
             Approvals.bind(campaign, "appr-2", payload, digest, :agent, "agent@example.test")

    assert {:error, :payload_hash_mismatch} =
             Approvals.bind(campaign, "appr-2", payload, "wrong", :human, "owner@example.test")

    assert {:ok, updated} =
             Approvals.bind(campaign, "appr-2", payload, digest, :human, "owner@example.test")

    assert updated.approval_id == "appr-2"

    activities = CampaignActivity.for_campaign!(campaign.id, authorize?: false)
    assert Enum.any?(activities, &(&1.action == :approved))
  end

  test "forge notify writes one approval event and ignores unknown sessions" do
    campaign = campaign("approval-sess-3")
    params = %{"session_id" => "approval-sess-3", "title" => "Gate waiting", "body" => "approve?"}

    assert {:ok, :recorded} = Approvals.ingest_notify(params)
    assert {:ok, :recorded} = Approvals.ingest_notify(params)

    events = CampaignEvent.for_campaign!(campaign.id, authorize?: false)
    assert length(Enum.filter(events, &(&1.source == :forge))) == 1
    assert {:ok, :skipped} = Approvals.ingest_notify(%{"session_id" => "unknown-session"})
  end

  test "the coding-agent client exposes only the documented reads and resolve" do
    assert function_exported?(Client, :gate_cards, 1)
    assert function_exported?(Client, :gate_history, 1)
    assert function_exported?(Client, :pulse, 1)
    assert function_exported?(Client, :resolve_gate, 3)
    refute function_exported?(Client, :enqueue, 2)
  end
end

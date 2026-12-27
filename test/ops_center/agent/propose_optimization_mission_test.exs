defmodule OpsCenter.Agent.ProposeOptimizationMissionTest do
  @moduledoc """
  `propose_optimization_mission` — the advisory, forward-looking sibling of
  `file_agent_finding`. Instead of surfacing something already wrong, it files a
  MEASURABLE platform optimization target a human can pick up.

  Proves:
    * a mission files a ticket in family "optimization-missions", status open,
      with the server-assigned NEXT B-NNN number, source key, structured mission
      body, and attribution;
    * a repeat {trigger_type, trigger_id} dedups (same ticket, no duplicate);
    * confidence derives impact (high→4, medium→3, low→2, nil→3), and an explicit
      impact/complexity arg wins;
    * the tool is reachable over /mcp (present in mcp_exposed_tools/0, classified
      :mission).
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Policy
  alias OpsCenter.Domain.OptimizationMissionFile
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem

  require Ash.Query

  setup do
    # The ops-agent MCP identity is a deliberately NON-admin key — it must be able
    # to file a mission without holding admin on the BacklogItem resource.
    agent = Factory.create!(:user)
    admin = Factory.create!(:admin)

    # A pre-existing ticket so "next number" is a real max+1, not B-1.
    {:ok, seed} =
      Factory.create_ticket(%{number: "B-900", title: "Seed", status: :open},
        authorize?: false
      )

    %{agent: agent, admin: admin, seed: seed}
  end

  test "a mission files a ticket with the next number, family, status, source, body + attribution",
       %{agent: agent, admin: admin} do
    assert {:ok, result} =
             file(agent, %{
               trigger_type: "cost",
               trigger_id: "example_app",
               title: "Shrink example_app idle VM footprint",
               objective: "Cut idle compute spend on example_app without hurting throughput.",
               dimension: "cost",
               metric: "monthly cgroup-attributed $ spend",
               baseline: "$412/mo",
               target: "≤ $300/mo",
               expected_benefit: "~$110/mo saved with no SLO impact.",
               how_to_measure: "cost_allocation_report for example_app over the following month is ≤ $300.",
               evidence: "CPU utilization averaged 6% over the last 30 days.",
               confidence: "medium"
             })

    assert result["status"] == "ok"
    assert result["number"] == "B-901"
    assert result["deduplicated"] == false
    assert result["backlog_status"] == "open"

    {:ok, item} = BacklogItem.by_number("B-901", actor: admin)
    assert item.family == "optimization-missions"
    assert item.status == :open
    assert item.source == "ops-agent:cost:example_app"
    # confidence "medium" → impact 3; no explicit complexity → 3.
    assert item.impact == 3
    assert item.complexity == 3
    assert item.title == "Shrink example_app idle VM footprint"

    # Structured mission sections are all present in the body.
    assert item.body =~ "**Objective:** Cut idle compute spend"
    assert item.body =~ "**Dimension:** cost"
    assert item.body =~ "**Metric:** monthly cgroup-attributed $ spend"
    assert item.body =~ "**Baseline → Target:** $412/mo → ≤ $300/mo"
    assert item.body =~ "**Expected benefit:** ~$110/mo saved"
    assert item.body =~ "**How to measure:** cost_allocation_report for example_app"
    assert item.body =~ "**Evidence:** CPU utilization averaged 6%"
    assert item.body =~ "**Confidence:** medium"
    assert item.body =~ "_Proposed by the ops agent from cost example_app_"

    # Attribution: the :filed activity row carries the non-admin MCP identity.
    {:ok, activities} = BacklogActivity.for_item(item.id, actor: admin)
    filed = Enum.find(activities, &(&1.action == :filed))
    assert filed.actor_id == agent.id
  end

  test "confidence derives impact (high→4, low→2, nil→3); explicit impact/complexity win", %{
    agent: agent,
    admin: admin
  } do
    base = %{
      title: "t",
      objective: "o",
      dimension: "latency",
      metric: "m",
      baseline: "b",
      target: "t",
      expected_benefit: "e",
      how_to_measure: "h"
    }

    assert {:ok, high} =
             file(
               agent,
               Map.merge(base, %{trigger_type: "logs", trigger_id: "hi", confidence: "high"})
             )

    {:ok, high_item} = BacklogItem.by_number(high["number"], actor: admin)
    assert high_item.impact == 4

    assert {:ok, low} =
             file(
               agent,
               Map.merge(base, %{trigger_type: "logs", trigger_id: "lo", confidence: "low"})
             )

    {:ok, low_item} = BacklogItem.by_number(low["number"], actor: admin)
    assert low_item.impact == 2

    assert {:ok, none} =
             file(agent, Map.merge(base, %{trigger_type: "logs", trigger_id: "none"}))

    {:ok, none_item} = BacklogItem.by_number(none["number"], actor: admin)
    assert none_item.impact == 3
    assert none_item.complexity == 3

    # Explicit impact/complexity override the confidence-derived defaults.
    assert {:ok, explicit} =
             file(
               agent,
               Map.merge(base, %{
                 trigger_type: "logs",
                 trigger_id: "explicit",
                 confidence: "low",
                 impact: 5,
                 complexity: 2
               })
             )

    {:ok, explicit_item} = BacklogItem.by_number(explicit["number"], actor: admin)
    assert explicit_item.impact == 5
    assert explicit_item.complexity == 2
  end

  test "a repeat {trigger_type, trigger_id} dedups: same ticket, no duplicate", %{
    agent: agent,
    admin: admin
  } do
    args = %{
      trigger_type: "utilization",
      trigger_id: "server1",
      title: "Rebalance server1 CPU",
      objective: "Even out CPU pressure on server1.",
      dimension: "utilization",
      metric: "p95 CPU %",
      baseline: "88%",
      target: "≤ 70%",
      expected_benefit: "Headroom for bursts, fewer throttles.",
      how_to_measure: "query_metrics cpu on server1 p95 ≤ 70% over a week."
    }

    assert {:ok, first} = file(agent, args)
    assert first["deduplicated"] == false

    # A second call (as the ops cron would make) must NOT file a duplicate.
    assert {:ok, second} = file(agent, %{args | title: "Rebalance server1 CPU (still)"})
    assert second["deduplicated"] == true
    assert second["number"] == first["number"]

    # Exactly one mission ticket exists for this source.
    {:ok, all} = BacklogItem.list(actor: admin)
    matching = Enum.filter(all, &(&1.source == "ops-agent:utilization:server1"))
    assert length(matching) == 1
  end

  test "the tool is exposed over /mcp and classified :mission" do
    assert :propose_optimization_mission in Policy.mcp_exposed_tools()
    assert Policy.classify_mcp_tool(:propose_optimization_mission) == :mission
    assert Policy.classify_mcp_tool("propose_optimization_mission") == :mission
    # A separate class from findings — separately revocable, not folded in.
    refute :propose_optimization_mission in Policy.finding_mcp_tools()
  end

  defp file(actor, args) do
    OptimizationMissionFile
    |> Ash.ActionInput.for_action(:file, args)
    |> Ash.run_action(actor: actor)
  end
end

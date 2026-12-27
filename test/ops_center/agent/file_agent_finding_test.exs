defmodule OpsCenter.Agent.FileAgentFindingTest do
  @moduledoc """
  B-226/B-227: the `file_agent_finding` MCP primitive — the durable counterpart
  to `create_action_proposal`. For a significant issue with NO bounded/allow-
  listed remediation, the agent files a backlog ticket a human picks up.

  Proves:
    * a finding files a ticket in family "ops-agent-findings", status open, with
      the NEXT B-NNN number, source key, recommended-action body, and attribution;
    * a repeat {trigger_type, trigger_id} dedups (same ticket, no duplicate);
    * severity derives impact (critical→5, else→3);
    * the non-admin ops-agent key cannot itself read the admin-gated resource.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.AgentFindingFile
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem

  setup do
    # The ops-agent MCP identity is a deliberately NON-admin key — it must be able
    # to file a finding without holding admin on the BacklogItem resource (whose
    # write policy is admin-only for the human /agent + import flows).
    agent = Factory.create!(:user)
    admin = Factory.create!(:admin)

    # A pre-existing ticket so "next number" is a real max+1, not B-1.
    {:ok, seed} =
      Factory.create_ticket(%{number: "B-900", title: "Seed", status: :open},
        authorize?: false
      )

    %{agent: agent, admin: admin, seed: seed}
  end

  test "a finding files a ticket with the next number, family, status, source + attribution",
       %{agent: agent, admin: admin} do
    assert {:ok, result} =
             file(agent, %{
               trigger_type: "alert",
               trigger_id: "alert-501",
               title: "Meili replica lag climbing on server2",
               summary: "adopted_hwm has trailed received_hwm by >1M for 40 minutes.",
               recommended_action: "Investigate the ZFS replication stream on server2.",
               severity: "warning",
               runbook: "docs/runbooks/meili-replica-lag.md"
             })

    assert result["status"] == "ok"
    assert result["number"] == "B-901"
    assert result["deduplicated"] == false
    assert result["backlog_status"] == "open"

    {:ok, item} = BacklogItem.by_number("B-901", actor: admin)
    assert item.family == "ops-agent-findings"
    assert item.status == :open
    assert item.source == "ops-agent:alert:alert-501"
    assert item.impact == 3
    assert item.complexity == 3
    assert item.title == "Meili replica lag climbing on server2"
    assert item.body =~ "**Recommended:** Investigate the ZFS replication stream on server2."
    assert item.body =~ "**Runbook:** docs/runbooks/meili-replica-lag.md"
    assert item.body =~ "_Surfaced by the ops agent from alert alert-501_"

    # Attribution: the :filed activity row carries the non-admin MCP identity.
    {:ok, activities} = BacklogActivity.for_item(item.id, actor: admin)
    filed = Enum.find(activities, &(&1.action == :filed))
    assert filed.actor_id == agent.id
  end

  test "critical severity derives impact 5; missing/other severity defaults to 3", %{
    agent: agent,
    admin: admin
  } do
    assert {:ok, crit} =
             file(agent, %{
               trigger_type: "alert",
               trigger_id: "alert-crit",
               title: "Postgres leader unreachable",
               summary: "Patroni reports no leader for 3 minutes.",
               recommended_action: "Page the on-call DBA.",
               severity: "critical"
             })

    {:ok, crit_item} = BacklogItem.by_number(crit["number"], actor: admin)
    assert crit_item.impact == 5

    assert {:ok, plain} =
             file(agent, %{
               trigger_type: "log_finding",
               trigger_id: "lf-77",
               title: "Repeated timeout in worker",
               summary: "Worker logs show recurring 30s timeouts.",
               recommended_action: "Review the worker's upstream dependency."
             })

    {:ok, plain_item} = BacklogItem.by_number(plain["number"], actor: admin)
    assert plain_item.impact == 3
  end

  test "a repeat {trigger_type, trigger_id} dedups: same ticket, no duplicate", %{
    agent: agent,
    admin: admin
  } do
    args = %{
      trigger_type: "alert",
      trigger_id: "alert-dedup",
      title: "Disk filling on server1",
      summary: "worst_pool_cap_pct at 92% and rising.",
      recommended_action: "Prune old ZFS snapshots on server1."
    }

    assert {:ok, first} = file(agent, args)
    assert first["deduplicated"] == false

    # A second call (as the 15-min cron would make) must NOT file a duplicate.
    assert {:ok, second} = file(agent, %{args | title: "Disk filling on server1 (still)"})
    assert second["deduplicated"] == true
    assert second["number"] == first["number"]

    # Exactly one findings ticket exists for this source.
    {:ok, all} = BacklogItem.list(actor: admin)
    matching = Enum.filter(all, &(&1.source == "ops-agent:alert:alert-dedup"))
    assert length(matching) == 1
  end

  test "a shipped finding no longer dedups — a re-fired trigger files a fresh ticket", %{
    agent: agent,
    admin: admin
  } do
    args = %{
      trigger_type: "alert",
      trigger_id: "alert-refire",
      title: "Service flapping",
      summary: "web flapped 5x in 10m.",
      recommended_action: "Check the health probe."
    }

    assert {:ok, first} = file(agent, args)
    {:ok, item} = BacklogItem.by_number(first["number"], actor: admin)

    # Human resolves + ships the ticket.
    {:ok, _} = BacklogItem.ship(item, %{summary: "Fixed the probe."}, actor: admin)

    # The alert re-fires later: a fresh ticket, not a dedup onto the shipped one.
    assert {:ok, second} = file(agent, args)
    assert second["deduplicated"] == false
    refute second["number"] == first["number"]
  end

  test "the non-admin agent key cannot itself write the backlog directly — the tool is the surface",
       %{agent: agent} do
    # The same non-admin key is refused a DIRECT backlog create (the BacklogItem
    # write policy is admin-only)...
    assert {:error, _} =
             Factory.create_ticket(%{number: "B-999", title: "direct"}, actor: agent)

    # ...yet file_agent_finding succeeds for it, because the deterministic filing
    # runs the inner create privileged. The tool, not the key's role, is the gate.
    assert {:ok, result} =
             file(agent, %{
               trigger_type: "alert",
               trigger_id: "alert-perm",
               title: "Something",
               summary: "diagnosis",
               recommended_action: "do a thing"
             })

    assert result["status"] == "ok"
  end

  defp file(actor, args) do
    AgentFindingFile
    |> Ash.ActionInput.for_action(:file, args)
    |> Ash.run_action(actor: actor)
  end
end

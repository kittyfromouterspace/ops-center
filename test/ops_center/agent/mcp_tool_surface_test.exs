defmodule OpsCenter.Agent.McpToolSurfaceTest do
  @moduledoc """
  B-806: the contract for the MCP tool surface (manifest §3.9).

  A model choosing among ~65 tools has only a name and a description. These
  assert the properties that make that choice possible — the ones whose absence
  let B-799 (a write-only comment surface) go unnoticed for months.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Agent.Policy

  # Every mutating tool, paired with the read tool that observes what it did.
  # Adding a write tool without adding it here is the failure this test exists
  # to catch — see the "every write is covered" test below.
  alias OpsCenter.Domain.Alert

  @write_to_read %{
    set_cron: "list_crons",
    delete_cron: "list_crons",
    run_cron_now: "cron_runs",
    pause_cron: "list_crons",
    resume_cron: "list_crons",
    set_process: "list_processes",
    delete_process: "list_processes",
    restart_process: "list_processes",
    pause_process: "list_processes",
    resume_process: "list_processes",
    create_backlog_item: "get_backlog_item",
    update_backlog_item: "get_backlog_item",
    ship_backlog_item: "backlog_activity",
    supersede_backlog_item: "backlog_activity",
    comment_backlog: "backlog_activity",
    # B-835: a soak is observed by the two soak reads (and its trail row).
    # `list_graduation_ready` is the one that matters operationally — it answers
    # "did this soak ever end?", which is the question a lapsed soak hides.
    soak_backlog_item: "list_soaking",
    claim_backlog_item: "list_backlog_claims",
    release_backlog_item: "list_backlog_claims",
    claim_alert_batch: "list_alert_claims",
    release_alert_batch: "list_alert_claims",
    mark_backlog_implemented: "list_backlog_claims",
    update_document: "get_document",
    remember_memory: "search_memory",
    stage_memory: "search_memory",
    set_config_key: "get_env",
    delete_config_key: "get_env",
    set_binding: "get_env",
    remove_binding: "get_env",
    set_secret: "get_env",
    regen_env: "deployment_status",
    repin_project: "deployment_status",
    # B-5108: the new row, then `provisioned`/`vm_ip`/`network_id` on it; the build.
    add_project: "get_project_by_slug",
    # B-5260: environment / environment_of on both project rows.
    link_environments: "get_project_by_slug",
    unlink_environments: "get_project_by_slug",
    promote_to_live: "deployment_status",
    # B-57: the APP_ENV line in get_env shows the effect.
    set_project_environment: "get_env",
    # B-39: the seated grant is not readable over MCP; the host's next report shows it.
    register_host_grant: "host_facts",
    refresh_test_from_live: "get_project_by_slug",
    provision_project: "get_project_by_slug",
    build_project: "active_builds",
    # B-24: the deploy key shows on build_agent's env (DEPLOY_KEY_<SLUG> fingerprint).
    setup_github: "get_env",
    # B-5130: the new cpu_units / memory_mb / disk_size_mb on the project row.
    set_project_resources: "get_project_by_slug",
    # B-67: the new name on the project row.
    rename_project: "get_project_by_slug",
    pin_role: "deployment_status",
    pause_project: "deployment_status",
    resume_project: "deployment_status",
    reevaluate: "deployment_status",
    recycle_vm: "deployment_status",
    file_agent_finding: "get_backlog_item",
    # B-2482: a verdict is read back in get_situation's `dispositions` history.
    record_disposition: "get_situation",
    propose_optimization_mission: "get_backlog_item",
    # The write side of the series queue is observed by the series read: anchor
    # state, recurrence count, and the episode history all move on a review.
    record_incident_review: "incident_series_detail",
    create_action_proposal: "list_action_proposals",
    # B-3042: a wave's every step and abort reason is on its status read.
    start_reboot_wave: "reboot_wave_status",
    set_release_channel: "release_channel_status",
    resume_release_channel: "release_channel_status",
    check_release_channel: "release_channel_status",
    dispatch_approved_action: "list_action_proposals",
    approve_action_proposal: "list_action_proposals",
    reject_action_proposal: "list_action_proposals",
    # B-1538: an acknowledged alert deliberately leaves `active_alerts`, so the
    # ONLY way to see what is muted is `acknowledged_alerts`. That makes the
    # write-names-its-read rule load-bearing here rather than a formality — a
    # mute nobody can enumerate is indistinguishable from a deleted rule.
    acknowledge_alert: "acknowledged_alerts",
    extend_alert_ack: "acknowledged_alerts",
    clear_alert_ack: "acknowledged_alerts",
    waive_advisory: "advisory_waivers",
    # B-3224: a recorded decision is only observable through its list read.
    defer_alert: "list_deferrals",
    # B-2829: no cert-list read tool exists — the observation path is the
    # SshCertSigner audit log (VictoriaLogs, service ops_center), which the
    # tool description names plainly per manifest §3.9's unobservable escape.
    mint_host_ssh_cert: "SshCertSigner",
    # B-5424: the inbox writes and where each one shows.
    send_ticket: "my_sent",
    assign_backlog_item: "my_inbox",
    unassign_backlog_item: "backlog_activity",
    accept_assignment: "my_inbox",
    decline_assignment: "my_sent",
    withdraw_ticket: "backlog_activity",
    triage_backlog_item: "get_backlog_item",
    set_ticket_owner: "list_assignees"
  }

  defp all_tools do
    [OpsCenter.Domain, OpsCenter.Planning, OpsCenter.CostAllocation]
    |> Enum.flat_map(&AshAi.Info.tools/1)
    |> Map.new(&{&1.name, &1})
  end

  describe "every write tool names the read tool that observes it" do
    test "the description points at a sibling" do
      tools = all_tools()

      for {write, read} <- @write_to_read, Map.has_key?(tools, write) do
        description = tools[write].description || ""

        assert description =~ read,
               """
               #{write}'s description does not mention #{read}.

               A write with no named read is how B-799 happened: comments were
               written for months and nothing could read them back, and nobody
               noticed because the tool list gave no hint a sibling was missing.
               """
      end
    end

    # `get_env` sits in @operator_write_mcp_tools because it lives on
    # FleetControl, but its own description says "Read-only, admin-gated" and it
    # mutates nothing — it renders a project's env surface with secret values
    # fingerprinted. It is a READ wearing a write classification.
    #
    # Deliberately not re-classified here: `classify_mcp_tool/1` feeds
    # `mcp_tool_allowed?/1`, the ops agent's read-only boundary, and moving a
    # tool across that line is an access-control change that deserves its own
    # decision rather than being a side effect of a test.
    @misclassified_reads [:get_env]

    # B-1538: the description shipped saying "within 90 days" while the resource
    # capped acknowledgements at 7 — a first draft's number that survived the
    # decision to lower it. A caller reading the tool list would have asked for 30
    # days and got a validation error with no hint why. Tool descriptions ARE the
    # interface for a model: a wrong bound in one is a wrong API.
    test "the acknowledge_alert description states the cap the resource actually enforces" do
      tools = all_tools()
      description = tools[:acknowledge_alert].description || ""
      cap = Alert.max_ack_days()

      assert description =~ "within #{cap} days",
             "acknowledge_alert's description must state the real cap (#{cap} days)"

      assert description =~ "#{Alert.reason_required_after_minutes()} minutes",
             "acknowledge_alert's description must state when a reason becomes required"
    end

    test "every exposed mutating tool is accounted for here" do
      mutating =
        (Policy.planning_write_mcp_tools() ++
           Policy.operator_write_mcp_tools() ++
           Policy.memory_write_mcp_tools() ++
           Policy.claim_mcp_tools() ++
           Policy.inbox_mcp_tools() ++
           Policy.dispatch_mcp_tools() ++
           Policy.propose_mcp_tools() ++
           Policy.finding_mcp_tools() ++
           Policy.mission_mcp_tools() ++
           Policy.verdict_mcp_tools() ++
           Policy.review_mcp_tools())
        |> Enum.reject(&(&1 in @misclassified_reads))
        |> MapSet.new()

      unmapped = MapSet.difference(mutating, MapSet.new(Map.keys(@write_to_read)))

      assert MapSet.size(unmapped) == 0,
             """
             These mutating tools have no read counterpart recorded:
             #{inspect(MapSet.to_list(unmapped))}

             Per manifest §3.9, a new write tool must name the read that
             observes it. If no such read exists, that is the bug — build it,
             or say plainly in the description that the effect is unobservable.
             """
    end
  end

  describe "listings are self-describing" do
    test "the backlog listings return an envelope, not a bare array" do
      tools = all_tools()

      for name <- [:list_backlog, :search_backlog, :backlog_history, :list_forked_backlog] do
        action = Ash.Resource.Info.action(tools[name].resource, tools[name].action)

        assert action.type == :action,
               "#{name} must be a generic action so its rows can be projected and counted"

        assert action.returns == Ash.Type.Map,
               "#{name} must return the {rows, total, truncated, next_offset} envelope"
      end
    end

    test "paged read tools say so in their description" do
      tools = all_tools()

      # A read that can exceed AshAi's silent 25-row cap must say what its
      # bound is; an unstated bound gets discovered by being wrong (B-801).
      for name <- [:backlog_activity, :list_backlog_claims, :list_incidents, :list_documents] do
        assert tools[name].description =~ "limit",
               "#{name} must state its row limit and how to page"
      end
    end
  end

  describe "records are addressed by the key humans use" do
    test "the backlog write tools take B-NNN, not a UUID" do
      tools = all_tools()

      for name <- [
            :comment_backlog,
            :ship_backlog_item,
            :supersede_backlog_item,
            :update_backlog_item
          ] do
        assert tools[name].identity == :unique_number,
               "#{name} must be keyed by number — everything else on the surface speaks B-NNN (B-804)"
      end
    end
  end
end

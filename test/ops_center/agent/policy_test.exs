defmodule OpsCenter.Agent.PolicyTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Policy
  alias OpsCenter.Factory

  test "classifies MCP tools into observe, forbidden, and unknown" do
    assert Policy.classify_mcp_tool(:list_projects) == :observe
    assert Policy.classify_mcp_tool("query_metrics") == :observe
    # B-350: cluster_status rides the read-only observability lane.
    assert Policy.classify_mcp_tool(:cluster_status) == :observe
    assert :cluster_status in Policy.read_only_mcp_tools()

    # Incident review agent, phase 1: the series queue and episode history are
    # pure reads on the same observability lane.
    assert Policy.classify_mcp_tool(:incident_review_queue) == :observe
    assert Policy.classify_mcp_tool(:incident_series_detail) == :observe

    # Phase 2: the review write is its own class — it writes, but it is not an
    # admin/operator control-plane write and never read-only.
    assert Policy.classify_mcp_tool(:record_incident_review) == :review

    assert Policy.classify_mcp_tool(:drain_server) == :forbidden
    assert Policy.classify_mcp_tool("create_project") == :forbidden

    assert Policy.classify_mcp_tool(:not_a_real_tool) == :unknown
    assert Policy.classify_mcp_tool("not_a_real_tool") == :unknown
  end

  test "read-only MCP allow-list exposes no known mutating tools" do
    allowed = Policy.read_only_mcp_tools()

    assert length(allowed) > 0
    assert MapSet.disjoint?(MapSet.new(allowed), MapSet.new(Policy.mutating_mcp_tools()))
    assert Enum.all?(allowed, &Policy.mcp_tool_allowed?/1)
  end

  test "AshAi MCP exposure is restricted to read-only tools" do
    admin = Factory.create!(:admin)

    exposed =
      AshAi.exposed_tools(
        otp_app: :ops_center,
        actor: admin,
        tools: Policy.read_only_mcp_tools()
      )

    exposed_names = MapSet.new(exposed, & &1.name)

    assert MapSet.equal?(exposed_names, MapSet.new(Policy.read_only_mcp_tools()))
    assert MapSet.disjoint?(exposed_names, MapSet.new(Policy.mutating_mcp_tools()))
  end

  test "all AshAi domain MCP tools are explicitly classified by policy" do
    admin = Factory.create!(:admin)

    unknown_tools =
      [otp_app: :ops_center, actor: admin]
      |> AshAi.exposed_tools()
      |> Enum.reject(
        &(Policy.classify_mcp_tool(&1.name) in [
            :observe,
            :forbidden,
            :write,
            :db_query,
            :dispatch,
            :propose,
            :finding,
            :mission,
            :claim,
            :inbox,
            :verdict,
            :review
          ])
      )
      |> Enum.map(& &1.name)

    assert unknown_tools == []
  end

  test "read-only tenant-DB query tool is its own :db_query class, admin-gated, exposed (B-528)" do
    assert Policy.classify_mcp_tool(:run_project_query) == :db_query
    assert Policy.db_query_mcp_tools() == [:run_project_query]

    # Own class — NOT folded into the read-only observation lane.
    refute Policy.mcp_tool_allowed?(:run_project_query)
    refute :run_project_query in Policy.read_only_mcp_tools()

    # But it IS reachable on /mcp (admin-gated at the ProjectQuery resource policy).
    assert :run_project_query in Policy.mcp_exposed_tools()

    assert MapSet.disjoint?(
             MapSet.new(Policy.read_only_mcp_tools()),
             MapSet.new(Policy.db_query_mcp_tools())
           )
  end

  test "record_incident_review is its own :review class, exposed on /mcp (2026-12-10)" do
    assert Policy.classify_mcp_tool(:record_incident_review) == :review
    assert Policy.review_mcp_tools() == [:record_incident_review]

    # It writes (publish/dismiss/follow-ups), so it is never an observation
    # tool — and it is not an infra primitive or an admin planning write either.
    refute Policy.mcp_tool_allowed?(:record_incident_review)
    refute :record_incident_review in Policy.read_only_mcp_tools()
    refute :record_incident_review in Policy.mutating_mcp_tools()
    refute :record_incident_review in Policy.planning_write_mcp_tools()

    # But it IS reachable on /mcp; the deterministic review contract is the gate.
    assert :record_incident_review in Policy.mcp_exposed_tools()

    assert MapSet.disjoint?(
             MapSet.new(Policy.read_only_mcp_tools()),
             MapSet.new(Policy.review_mcp_tools())
           )
  end

  test "dispatch_approved_action is its own :dispatch class, exposed on /mcp (B-544)" do
    assert Policy.classify_mcp_tool(:dispatch_approved_action) == :dispatch
    assert Policy.dispatch_mcp_tools() == [:dispatch_approved_action]
    assert :dispatch_approved_action in Policy.mcp_exposed_tools()

    # Not an observation tool, and never confused with the forbidden set.
    refute Policy.mcp_tool_allowed?(:dispatch_approved_action)
    refute :dispatch_approved_action in Policy.mutating_mcp_tools()
    refute :dispatch_approved_action in Policy.read_only_mcp_tools()
  end

  test "create_action_proposal is its own :propose class, exposed on /mcp (B-545)" do
    assert Policy.classify_mcp_tool(:create_action_proposal) == :propose
    # B-3042: start_reboot_wave shares the lane — it only authors reboot_host
    # proposals that still need approval.
    assert Policy.propose_mcp_tools() == [:create_action_proposal, :start_reboot_wave]
    assert :create_action_proposal in Policy.mcp_exposed_tools()

    # Not an observation tool, never in the forbidden set, and distinct from
    # dispatch — it authors a proposal, it does not execute one.
    refute Policy.mcp_tool_allowed?(:create_action_proposal)
    refute :create_action_proposal in Policy.mutating_mcp_tools()
    refute :create_action_proposal in Policy.read_only_mcp_tools()
    refute :create_action_proposal in Policy.dispatch_mcp_tools()
  end

  test "approve/reject_action_proposal are operator writes, exposed on /mcp, never agent-observable (B-1570)" do
    for tool <- [:approve_action_proposal, :reject_action_proposal] do
      assert Policy.classify_mcp_tool(tool) == :write
      assert tool in Policy.operator_write_mcp_tools()
      assert tool in Policy.mcp_exposed_tools()

      # The agent's read-only boundary must never admit them: an agent that
      # could reach its own approval tool collapses the propose → approve →
      # dispatch separation. They are also NOT dispatch/propose-class tools —
      # they decide proposals, they neither author nor execute them.
      refute Policy.mcp_tool_allowed?(tool)
      refute tool in Policy.mutating_mcp_tools()
      refute tool in Policy.dispatch_mcp_tools()
      refute tool in Policy.propose_mcp_tools()
      refute tool in Policy.read_only_mcp_tools()
    end
  end

  test "B-5108: add/provision/build_project are admin writes on /mcp; raw create/update_project stay forbidden" do
    for tool <- [:add_project, :provision_project, :build_project, :set_project_resources] do
      assert Policy.classify_mcp_tool(tool) == :write
      assert tool in Policy.operator_write_mcp_tools()
      assert tool in Policy.mcp_exposed_tools()
      refute Policy.mcp_tool_allowed?(tool)
    end

    for tool <- [:create_project, :update_project] do
      assert Policy.classify_mcp_tool(tool) == :forbidden
      refute tool in Policy.mcp_exposed_tools()
    end
  end

  test "B-67: rename_project is an operator write on /mcp, like set_project_resources" do
    assert Policy.classify_mcp_tool(:rename_project) == :write
    assert Policy.classify_mcp_tool("rename_project") == :write
    assert :rename_project in Policy.operator_write_mcp_tools()
    assert :rename_project in Policy.mcp_exposed_tools()
    refute :rename_project in Policy.mutating_mcp_tools()
    # The read-only observe class is for reads only, as for set_project_resources.
    refute Policy.mcp_tool_allowed?(:rename_project)

    tool_names = OpsCenter.Domain |> AshAi.Info.tools() |> Enum.map(& &1.name)
    assert :rename_project in tool_names
  end

  test "backlog claim tools are their own :claim class, exposed on /mcp, not admin-gated writes" do
    for tool <- Policy.claim_mcp_tools() do
      assert Policy.classify_mcp_tool(tool) == :claim
      assert tool in Policy.mcp_exposed_tools()

      # A claim is a report about the caller's own work, not a ticket edit —
      # so it is separately revocable and never folded into the admin-only
      # planning writes or the read-only observation lane.
      refute Policy.mcp_tool_allowed?(tool)
      refute tool in Policy.read_only_mcp_tools()
      refute tool in Policy.planning_write_mcp_tools()
      refute tool in Policy.mutating_mcp_tools()
    end

    # Reading the working set IS pure observation, and stays in that lane.
    assert Policy.classify_mcp_tool(:list_backlog_claims) == :observe
    assert Policy.mcp_tool_allowed?(:list_backlog_claims)
  end

  test "planning write tools classify as :write and ride mcp_exposed_tools (B-291)" do
    for tool <- Policy.planning_write_mcp_tools() do
      assert Policy.classify_mcp_tool(tool) == :write
      refute Policy.mcp_tool_allowed?(tool)
      assert tool in Policy.mcp_exposed_tools()
    end

    # The exposed surface = read-only ++ writes; writes are not in the read list.
    assert MapSet.disjoint?(
             MapSet.new(Policy.read_only_mcp_tools()),
             MapSet.new(Policy.planning_write_mcp_tools())
           )
  end

  test "project-memory tools: search reads, remember writes, both exposed (B-244/B-245)" do
    assert Policy.classify_mcp_tool(:search_memory) == :observe
    assert Policy.mcp_tool_allowed?(:search_memory)
    assert :search_memory in Policy.read_only_mcp_tools()

    for tool <- [:remember_memory, :stage_memory] do
      assert Policy.classify_mcp_tool(tool) == :write
      refute Policy.mcp_tool_allowed?(tool)
      assert tool in Policy.memory_write_mcp_tools()
    end

    for tool <- [:search_memory, :remember_memory, :stage_memory] do
      assert tool in Policy.mcp_exposed_tools()
    end

    # Memory writes are open to any key, so they must NOT be in the admin-only
    # planning write list.
    assert MapSet.disjoint?(
             MapSet.new(Policy.memory_write_mcp_tools()),
             MapSet.new(Policy.planning_write_mcp_tools())
           )
  end

  test "operator control-plane write tools classify as :write and ride mcp_exposed_tools (B-340)" do
    for tool <- Policy.operator_write_mcp_tools() do
      assert Policy.classify_mcp_tool(tool) == :write
      refute Policy.mcp_tool_allowed?(tool)
      assert tool in Policy.mcp_exposed_tools()
    end

    # Operator writes are admin-only, not read-only, and not the retired
    # consul-vms mutators.
    assert MapSet.disjoint?(
             MapSet.new(Policy.read_only_mcp_tools()),
             MapSet.new(Policy.operator_write_mcp_tools())
           )

    # B-340: the dead-table VM tools are gone from every policy list.
    for retired <- [:start_vm, :stop_vm, :restart_vm] do
      refute retired in Policy.mcp_exposed_tools()
      refute retired in Policy.mutating_mcp_tools()
    end
  end

  test "classifies proposal actions with deterministic approval outcomes" do
    assert %{
             risk_level: :observe,
             status: :draft,
             approval_required?: false
           } = Policy.classify_proposal("list_servers")

    assert %{
             risk_level: :guarded,
             status: :awaiting_approval,
             approval_required?: true
           } = Policy.classify_proposal(:drain_server)

    # B-1567: a maintenance step proposes as guarded (human approval) and can
    # never land in the executor unapproved.
    assert %{
             risk_level: :guarded,
             status: :awaiting_approval,
             approval_required?: true
           } = Policy.classify_proposal(:restart_host_unit)

    # B-1571: same for a bounded package update.
    assert %{
             risk_level: :guarded,
             status: :awaiting_approval,
             approval_required?: true
           } = Policy.classify_proposal(:apply_host_updates)

    assert Policy.executable_proposal?(%{tool_name: "apply_host_updates", status: :approved})

    # B-1599: a guest image rebuild is guarded (human approval) while :deploy —
    # shipping new code — stays forbidden outright.
    assert %{
             risk_level: :guarded,
             status: :awaiting_approval,
             approval_required?: true
           } = Policy.classify_proposal(:rebuild_guest_image)

    assert Policy.executable_proposal?(%{tool_name: "rebuild_guest_image", status: :approved})

    assert %{risk_level: :destructive, status: :rejected} = Policy.classify_proposal(:deploy)

    # B-1609: a one-VM recycle is guarded (human approval) and executable.
    assert %{risk_level: :guarded, status: :awaiting_approval} =
             Policy.classify_proposal(:recycle_vm)

    assert Policy.executable_proposal?(%{tool_name: "recycle_vm", status: :approved})

    assert Policy.executable_proposal?(%{tool_name: "restart_host_unit", status: :approved})

    refute Policy.executable_proposal?(%{
             tool_name: "restart_host_unit",
             status: :awaiting_approval
           })

    assert %{
             risk_level: :destructive,
             status: :rejected,
             approval_required?: false
           } = Policy.classify_proposal("direct_db_write")

    assert %{
             risk_level: :destructive,
             status: :rejected,
             approval_required?: false
           } = Policy.classify_proposal("brand_new_tool")
  end

  test "only approved low-risk executor tools are executable" do
    assert Policy.executable_tools() == [
             :acknowledge_alert,
             :extend_alert_ack,
             :attach_log_finding_diagnosis,
             # B-1567: the first infra-mutating executable — bounded at dispatch
             # by Maintenance.Dispatcher, not by this list alone.
             :restart_host_unit,
             # B-3220: declared-unit restart, fenced by ManagedService policy.
             :restart_managed_unit,
             # B-1571: bounded package updates — explicit list, upgrades-only
             # on the host, pre-apt ZFS snapshot first.
             :apply_host_updates,
             # B-1599: a same-commit guest image rebuild — guarded until soaked.
             :rebuild_guest_image,
             # B-1609: one-VM recycle, fenced by Maintenance.VmRecycle.
             :recycle_vm,
             # B-1539 slice 4: the reboot rung — dry-run only until slice 4b.
             :reboot_host
           ]

    assert Policy.executable_proposal?(%{tool_name: "acknowledge_alert", status: :approved})

    refute Policy.executable_proposal?(%{
             tool_name: "acknowledge_alert",
             status: :awaiting_approval
           })

    refute Policy.executable_proposal?(%{tool_name: "drain_server", status: :approved})
    refute Policy.executable_proposal?(%{tool_name: "deploy", status: :approved})
  end
end

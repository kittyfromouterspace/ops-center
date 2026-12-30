defmodule OpsCenter.Agent.Policy do
  @moduledoc """
  Deterministic policy gates for agent tool access and proposals.

  B-226 starts with a strict read-only MCP boundary: the agent may observe
  OpsCenter state through allow-listed tools, but it may not mutate, execute,
  deploy, suppress, acknowledge, write secrets, or call raw infrastructure
  primitives through MCP.
  """

  @read_only_mcp_tools [
    :list_projects,
    # B-21: project crons — the spec and its run history (pure reads).
    :list_crons,
    :cron_runs,
    # B-46: declared background processes and their latest state (a read).
    :list_processes,
    :get_project_by_slug,
    # B-320: real deploy/build/VM state (replica_states + project_intents +
    # build_queue + VictoriaLogs). Replaced the dead-table list_deployments/
    # recent_deployments/active_deployments tools.
    :deployment_status,
    :active_builds,
    # B-2016: change-failure rate — a pure read over swaps + incidents.
    :change_failure_rate,
    # B-2321: build/gate step-timing percentiles (pure read).
    :step_timing_stats,
    # B-350: Patroni HA topology (leader / member lag / failover tags).
    :cluster_status,
    # B-589: HAProxy backend health (the routing truth heartbeat can't prove).
    :haproxy_backends,
    # B-590: raw Firecracker inventory incl. unregistered VMs (e.g. chat-service).
    :running_vms,
    :list_servers,
    :list_vms,
    :get_vm_logs,
    :get_logs,
    :list_log_sources,
    :list_health_checks,
    :active_alerts,
    :recent_alerts,
    # B-1539 slice 1. Read-only by construction: the planner is a pure function
    # over observed facts and performs no action, so these belong in the
    # observation lane rather than beside the guarded maintenance tools a later
    # slice will add.
    :plan_host_maintenance,
    :plan_fleet_maintenance,
    # B-3042: the reboot wave's read side.
    :reboot_wave_status,
    # B-4874: the release channel's read side (settings, signer fingerprints,
    # recent releases and their events).
    :release_channel_status,
    # B-1610: the rule → remediation-owner map. Read-only (pure over the
    # compiled rule registry).
    :remediation_coverage,
    # B-1538: the muted board. Read-only, and the counterweight to `active_alerts`
    # no longer showing acknowledged rows.
    :acknowledged_alerts,
    # B-2318: one {project, category} batch of owned alerts + its live claims,
    # and the working set of batch claims. Read-only.
    :alert_work_batch,
    :list_alert_claims,
    # Active advisory waivers: waived advisories leave the alert board entirely.
    :advisory_waivers,
    # B-3224: recorded alert decisions — read-only, like advisory waivers.
    :list_deferrals,
    :query_metrics,
    # B-2479: open log findings (read side of attach_log_finding_diagnosis).
    :list_log_findings,
    # B-2481: the shadow situation queue, its evidence bundle, and entity timelines.
    :situations,
    :get_situation,
    :entity_timeline,
    # B-2620: sage-vs-owner verdict agreement (read-only).
    :disposition_agreement,
    # B-2621 part 2: alert path vs situation path, shadow week (read-only).
    :situation_notification_shadow,
    # B-434: per-server ZFS / dataset / snapshot / per-mount storage facts.
    :host_facts,
    # B-435: per-node meili index state + per-DB sizes (already collected,
    # now agent-queryable).
    :index_state,
    :list_databases,
    # Off-mesh project-node health.
    :project_node_status,
    # Planning-store read surface (B-289) — backlog + incidents visibility.
    :list_backlog,
    :backlog_history,
    :get_backlog_item,
    :search_backlog,
    # B-799: the read side of comment_backlog — the ticket's activity trail
    # (comments, ship narrative, status flips) with who wrote each row.
    :backlog_activity,
    :list_incidents,
    :unreviewed_incidents,
    # Incident review agent (phase 1): the series-grouped queue and its
    # episode history. Both are pure reads; the reviewer's WRITE is phase 2 and
    # gets its own class.
    :incident_review_queue,
    :incident_series_detail,
    # Backlog claims — who is working on which ticket, from which host. Read
    # surface: seeing the working set (and any fork) is pure observation.
    :list_backlog_claims,
    :list_forked_backlog,
    # B-835: soak visibility. Both are pure observation — `list_graduation_ready`
    # reports which soak windows have elapsed and graduates nothing, because a
    # soak ends when a human reads what it observed and decides.
    :list_soaking,
    :list_graduation_ready,
    # B-5424: the caller's own inbox and requests, who can be assigned in a
    # mission, and the admin's list of tickets nobody owns. Pure reads.
    :my_inbox,
    :my_sent,
    :list_assignees,
    :list_unowned_backlog,
    # Planning documents (B-295) — read surface.
    :list_documents,
    :get_document,
    :search_documents,
    # Project memory (B-244/B-245) — read surface, open to any authenticated key.
    :search_memory,
    # B-805: the read side of create_action_proposal. Scoped by the resource
    # policy — an admin sees every proposal, anyone else only the ones they
    # authored — so it is pure observation and belongs here.
    :list_action_proposals,
    # B-800: MCP call audit — which tools are used, which error, which are huge.
    :mcp_tool_usage,
    # Fleet cost allocation (B-671, epic B-668) — read surface: raw monthly usage
    # + the per-mission-group recharge report.
    :project_usage_monthly,
    :cost_allocation_report
  ]

  @mutating_mcp_tools [
    :drain_server,
    :bring_server_online,
    :resolve_alert,
    :create_project,
    :update_project
  ]

  # Operator control-plane write tools (B-340). Like the planning writes, these
  # ARE exposed on /mcp — but the FleetControl Ash policy gates them to admins
  # (authorize_if platform_role == :admin), so a user/mission_user key is
  # rejected at the action. They codify the recurring manual leader-SQL/rpc ops
  # (repin desired_version, pause/resume, reevaluate, recycle a stale VM) and
  # replace the retired start_vm/stop_vm/restart_vm (dead consul vms table).
  @operator_write_mcp_tools [
    # B-21: project crons (CronControl, admin-gated, OperatorAction audit).
    :set_cron,
    :delete_cron,
    :run_cron_now,
    :pause_cron,
    :resume_cron,
    # B-46: background processes (ProcessControl, admin-gated, OperatorAction audit).
    :set_process,
    :delete_process,
    :restart_process,
    :pause_process,
    :resume_process,
    :repin_project,
    # B-4874: release channel settings and resume. Admin-gated by the
    # ReleaseChannel policy. The signers are deliberately NOT a tool: they come
    # from the operator's install playbook (Release.Bootstrap.set_release_signers).
    :set_release_channel,
    :resume_release_channel,
    # B-5134: look for a new release now (admin-gated by the ReleaseChannel policy).
    :check_release_channel,
    # B-2829 (H9-P2) — mint a short-lived ops-agent host credential. A
    # deliberate, audited, admin-gated credential action (principal locked to
    # ops-agent, TTL <= 4h): never ambient, never read-only.
    :mint_host_ssh_cert,
    # B-892 — the per-ROLE counterpart to repin_project. Same admin gate; a
    # narrower blast radius, since it holds one composition entry still instead
    # of freezing every role including the customer-facing one.
    :pin_role,
    :pause_project,
    :resume_project,
    # B-5108: add / provision / build a tenant project (FleetControl, admin).
    # provision_project also needs an open break-glass window.
    :add_project,
    :provision_project,
    :build_project,
    # B-5260: link / unlink a test and a live project (FleetControl, admin).
    :link_environments,
    :unlink_environments,
    :promote_to_live,
    # B-57: a project's environment (APP_ENV for laravel/php_plain), audited.
    :set_project_environment,
    :refresh_test_from_live,
    # B-39: a host's internal-API credential from its hash (FleetControl, admin).
    :register_host_grant,
    # B-24: GitHub deploy key + webhook through the connected account (admin).
    :setup_github,
    # B-5130: bounded cpu/memory/disk change (FleetControl, admin).
    :set_project_resources,
    # B-67: display name only (FleetControl; admin or the project's owner).
    :rename_project,
    :reevaluate,
    :recycle_vm,
    # B-389 env/config/secret-binding surface (admin-gated by FleetControl policy)
    :regen_env,
    :set_config_key,
    :delete_config_key,
    :set_binding,
    :remove_binding,
    :set_secret,
    :get_env,
    # B-1538 alert triage. Admin-gated by the Alert policy
    # (`action_type([:create, :update, :destroy]) -> platform_role == :admin`),
    # exactly like the planning writes: enforcement is on the action, not on
    # omission from this list.
    #
    # Note this is the OPERATOR path and is deliberately separate from the
    # `:acknowledge_alert` entry in @guarded_action_tools below, which is the
    # AGENT path — a proposal that a human must approve and that
    # `Agent.Executor` then caps at 30 minutes. Same verb, two very different
    # blast radii: an operator may accept a risk for up to 7 days, an agent may
    # quiet something for half an hour while it looks at it.
    :acknowledge_alert,
    :extend_alert_ack,
    :clear_alert_ack,
    # Advisory "not affected" record, admin-gated by the AdvisoryWaiver policy.
    :waive_advisory,
    # B-3224: a human-owned deferral record, admin-gated like a waiver.
    :defer_alert,
    # B-1570: the human decision over MCP. Admin-gated by the
    # AgentActionProposal policy (`action_type([:create, :update, :destroy])
    # -> platform_role == :admin`) — the ops-agent key can author (propose) and
    # dispatch but can NEVER approve; an agent holding its own approval tool
    # collapses the whole separation. The approval surface is the coding-agent service
    # dashboard's /approvals page (/agent retired with B-1169, the XMPP bridge
    # with B-1063).
    :approve_action_proposal,
    :reject_action_proposal
  ]

  # Planning-store write tools (B-291). Unlike the infra mutators above, these
  # ARE exposed on /mcp — but the BacklogItem Ash policy gates them to admins, so
  # a user/mission_user key is rejected at the action. Enforcement is on the
  # action, not tool-list omission. They are mutating, never read-only.
  @planning_write_mcp_tools [
    :create_backlog_item,
    :update_backlog_item,
    :ship_backlog_item,
    :supersede_backlog_item,
    :comment_backlog,
    # B-835: flips a ticket to :soak (deployed, observing, not yet trusted) and
    # records its window — a status write, so admin-gated like the rest.
    :soak_backlog_item,
    # B-5424: admin triage of a sent ticket, and a mission's ticket owner.
    :triage_backlog_item,
    :set_ticket_owner,
    :update_document
  ]

  # Project-memory write (B-244/B-245). Unlike planning writes (admin-only), this
  # is open to ANY authenticated key — the MemoryEntry Ash policy authorizes on
  # `actor_present()`, matching the "reuse user keys" decision. Still a mutating
  # tool, so it is exposed explicitly here, never read-only.
  @memory_write_mcp_tools [
    :remember_memory,
    :stage_memory
  ]

  # Read-only tenant-DB query (B-528). Its own class — it is read-only, but it
  # reads LIVE tenant data (not just ops_center metadata like the :observe tools),
  # so it is separately revocable and NOT folded into @read_only_mcp_tools. Exposed
  # on /mcp but gated by the ProjectQuery Ash policy (B-531): a caller tagged with a
  # User.db_query_group is confined to that mission group (overriding admin — a
  # app_a-tagged key can't reach app_b); an untagged caller gets the
  # default admin-or-member rule. Only Project.agent_query_enabled projects are
  # reachable, and the query runs as a read-only <slug>_ro role.
  @db_query_mcp_tools [
    :run_project_query
  ]

  # Incident post-mortem review (2026-12-10). Its own class: it WRITES — it
  # publishes a series write-up, dismisses a series, and files follow-up tickets
  # — but it is not an operator control-plane write and not admin-gated. The
  # deterministic review contract in OpsCenter.Domain.IncidentReview is the
  # gate: stale-group refusal, one-anchor-per-series, template validation,
  # bounded follow-up taxonomy. Kept out of @read_only_mcp_tools (a reviewer can
  # never be an observer) and out of @mutating_mcp_tools (which is for infra
  # primitives). the coding-agent service enables it through the `incident_review_mode`
  # setting, so it is separately revocable from every other write class.
  @review_mcp_tools [
    :record_incident_review
  ]

  @guarded_action_tools [
    :acknowledge_alert,
    :extend_alert_ack,
    :attach_log_finding_diagnosis,
    :drain_server,
    :bring_server_online,
    :resolve_alert,
    # B-1567 (B-1539 slice 2): one approved restart_units step. Guarded like
    # every infra-touching proposal — the dispatcher re-computes the plan from
    # live facts at dispatch time, so approval covers the ACTION CLASS
    # (restart an owed unit on a named host), not a stale snapshot of it.
    :restart_host_unit,
    # B-3220: a declared host unit with an opt-in ManagedService policy.
    # Human-approved first; graduate individual units via AutoApprove later.
    :restart_managed_unit,
    # B-1571 (slice 3): one approved, bounded apply_updates step — an explicit
    # package list, `apt-get install --only-upgrade` on the host (upgrades
    # only, never installs), a pre-apt ZFS snapshot of the OS datasets as the
    # rollback anchor, the same recomputed-plan + fleet-lease fences. A
    # `dry_run: true` arg on the proposal runs the simulation only.
    :apply_host_updates,
    # B-1599 (policy decision 2026-09-26): rebuild a project's guest image from
    # the commit it ALREADY runs — GuestImageStale's remediation. Narrower than
    # :deploy (which stays forbidden: shipping new code is not an agent action):
    # it can only re-run the deployed commit's build. Still classified guarded;
    # since 2026-11-03 it is approved by policy for a stale-image alert on a
    # project with two live hosts (OpsCenter.Agent.ImageRebuildAuto, B-1599).
    # A single-homed project's rebuild stays with a human.
    :rebuild_guest_image,
    # B-1609: recycle ONE project VM on ONE server — the remediation ~10 alert
    # classes name. Fenced by OpsCenter.Maintenance.VmRecycle (not paused, no
    # swap in flight, a single placement on the server, a healthy peer
    # elsewhere, a fleet-wide 30-min per-project cooldown). Guarded until
    # graduated through B-1611's auto-approve.
    :recycle_vm,
    # B-1539 slice 4: the reboot rung, SHADOW FIRST — only `dry_run: true`
    # acts (recomputed plan + every precondition); a live reboot is refused
    # until the fusebox primitive + sudoers grant exist (slice 4b).
    :reboot_host,
    # B-3046: a reboot wave's single human gate. Approvable (guarded) but NOT in
    # @executable_tools: nothing dispatches it. Its approval is what lets
    # OpsCenter.Agent.WaveReboot approve that wave's own reboot_host proposals.
    :reboot_wave,
    # B-4874: a platform release's single human gate. Approval-only, like
    # reboot_wave: ReleaseChannel.Rollout walks the release once a PERSON
    # approved it (a policy auto-approval never opens it).
    :apply_release,
    # B-5140: a `latest` project's new tag. Approval-only: LatestTag repins
    # once a PERSON approved it (a policy auto-approval never does).
    :apply_tag,
    # B-5261: go live / add a test environment. Approval-only: GoLive applies
    # it once a PERSON approved it (a policy auto-approval never does).
    :go_live,
    # B-5262: promote a build test ran to live. Approval-only, like go_live.
    :promote_to_live,
    # B-5264: refresh test's database from live through anonymisation.
    # Approval-only: Environments.Refresh runs it once a PERSON approved it.
    :refresh_test_from_live
  ]

  @forbidden_action_tools [
    :create_project,
    :update_project,
    :ssh_mutation,
    :ansible_apply,
    :fusebox_rpc,
    :direct_db_write,
    :inspect_secret,
    :git_push,
    :deploy
  ]

  @executable_tools [
    :acknowledge_alert,
    :extend_alert_ack,
    :attach_log_finding_diagnosis,
    # B-1567: the first infrastructure-mutating tool this list has ever held.
    # Bounded four ways at dispatch: the recomputed plan must still be
    # actionable, the unit must still be owed, the HOST must advertise the
    # unit (sudo-probed, asked not mirrored), and the fleet-wide maintenance
    # lease must be free. See OpsCenter.Maintenance.Dispatcher.
    :restart_host_unit,
    # B-3220: a declared host unit with an opt-in ManagedService policy.
    # Human-approved first; graduate individual units via AutoApprove later.
    :restart_managed_unit,
    # B-1571: bounded package updates through the same spine — explicit
    # package list, upgrades-only on the host, pre-apt ZFS snapshot first.
    :apply_host_updates,
    # B-1599: a same-commit image rebuild through the normal build path, fenced
    # by OpsCenter.Maintenance.ImageRebuild (no pinned intent, no push or build
    # in flight, never bare metal).
    :rebuild_guest_image,
    # B-1609: one-VM recycle through the operator mechanism, fenced by
    # OpsCenter.Maintenance.VmRecycle.
    :recycle_vm,
    # B-1539 slice 4: dry-run only (Maintenance.Dispatcher.reboot_host/2).
    :reboot_host
  ]

  # The single gated infra-mutation MCP tool (B-544 / OC-C). Exposed on /mcp like
  # the other write tools, but it is NOT itself a mutating primitive: it only
  # dispatches an already-approved, allow-listed AgentActionProposal (the
  # @executable_tools set above), re-validated server-side. Its own resource
  # policy is `actor_present` (so the non-admin ops-agent key can reach it); the
  # allow-list + approval token are the real gate. See OpsCenter.Domain.ActionDispatch.
  @dispatch_mcp_tools [
    :dispatch_approved_action
  ]

  # The create-side mirror of the dispatch primitive (B-545 / consolidation §5).
  # Its own class so it is opt-in and separately revocable. Like dispatch it is
  # exposed on /mcp with an `actor_present` resource policy, but it is NOT a
  # mutating primitive: it only AUTHORS an AgentActionProposal, classified
  # server-side (guarded → awaiting_approval, observe → draft, forbidden/unknown →
  # rejected). It can never mint an :approved proposal, and it touches no infra.
  # See OpsCenter.Domain.ActionProposalCreate.
  @propose_mcp_tools [
    :create_action_proposal,
    # B-3042: starts/resumes a reboot wave. Same lane as create_action_proposal:
    # a dry run reboots nothing, and a real wave only AUTHORS `reboot_host`
    # proposals that still go through approval and the Dispatcher's fences.
    :start_reboot_wave
  ]

  # The durable "unbounded finding" counterpart to create_action_proposal
  # (B-226/B-227 sanctioned low-risk agent action: "create a backlog candidate /
  # incident draft note"). Its own class so it is opt-in and separately
  # revocable. Exposed on /mcp with an `actor_present` resource policy, but it is
  # NOT a mutating infra primitive: it only FILES a backlog ticket (family
  # "ops-agent-findings", status open) for a human to pick up, deduped on
  # {trigger_type, trigger_id}. It touches no infrastructure.
  # See OpsCenter.Domain.AgentFindingFile.
  @finding_mcp_tools [
    :file_agent_finding
  ]

  # The advisory, forward-looking sibling of file_agent_finding (a suggested
  # MEASURABLE platform optimization target, not a problem report). Its own class
  # so it is opt-in and separately revocable — do NOT fold into findings. Exposed
  # on /mcp with an `actor_present` resource policy, but it is NOT a mutating infra
  # primitive: it only FILES a backlog ticket (family "optimization-missions",
  # status open) for a human to pick up, deduped on {trigger_type, trigger_id}. It
  # touches no infrastructure. See OpsCenter.Domain.OptimizationMissionFile.
  @mission_mcp_tools [
    :propose_optimization_mission
  ]

  # Backlog claim tools. Their own class, deliberately NOT folded into the
  # admin-only @planning_write_mcp_tools: a claim is not a ticket edit, it is a
  # report about the caller's own work ("I am on B-742 from claude_code@laptop",
  # "the code is done on this checkout, undeployed"). The BacklogClaim policy
  # authorizes on `actor_present()` so the deliberately non-admin agent keys can
  # attribute their work — unattributed work is the failure mode being closed.
  # They write no infrastructure and cannot edit a ticket's scope, scores, or
  # body; the one ticket field they touch is status → :implemented_local, paired
  # with the claim that names the checkout holding the code.
  # B-2482: a verdict on a correlated SITUATION (shadow dashboard output). Its own
  # class, like findings: it writes an append-only verdict row and — only in
  # mode "live" — the situation's own status. It cannot touch an alert, a
  # notification, routing, approval or any infrastructure, and the server
  # re-checks every cited signal against the situation's evidence.
  @verdict_mcp_tools [
    :record_disposition
  ]

  # B-5424: sending a ticket and answering an assignment. Their own class,
  # like claims: any key may call them and the ticket's policy decides (a
  # member of the mission, the requester, the assignee). They write no
  # infrastructure and cannot edit a ticket's body, status or scope; accept
  # may set the two scores, and withdraw defers the caller's own ticket.
  @inbox_mcp_tools [
    :send_ticket,
    :assign_backlog_item,
    :unassign_backlog_item,
    :accept_assignment,
    :decline_assignment,
    :withdraw_ticket
  ]

  @claim_mcp_tools [
    :claim_backlog_item,
    :release_backlog_item,
    :mark_backlog_implemented,
    # B-2318: the same advisory-lease contract on an alert batch. A claim also
    # holds the batch's notifications while it is live — still no
    # infrastructure write, and the board keeps showing every alert.
    :claim_alert_batch,
    :release_alert_batch
  ]

  # Approval-only gates: guarded (a human approves them) but nothing EXECUTES
  # them — the approval itself is what a long-running workflow reads. B-3046:
  # a reboot wave's single gate. Dispatching one is a no-op success that says
  # so, never an allow-list refusal (2026-11-24: the /approvals page approved
  # the first real wave's gate and then reported "dispatch was refused").
  @approval_only_tools [
    :reboot_wave,
    :apply_release,
    :apply_tag,
    :go_live,
    :promote_to_live,
    :refresh_test_from_live
  ]

  @doc "Guarded tools whose approval is the whole action (nothing dispatches them)."
  def approval_only_tools, do: @approval_only_tools

  @doc "True for a proposal of an approval-only tool."
  def approval_only?(%{tool_name: tool_name}) do
    case normalize_tool_name(tool_name) do
      {:ok, tool} -> tool in @approval_only_tools
      :error -> false
    end
  end

  def approval_only?(_), do: false

  @doc "Read-only AshAi tools — safe for any authenticated actor to observe."
  def read_only_mcp_tools, do: @read_only_mcp_tools

  @doc "Role-gated planning write tools (admin enforced by the resource policy)."
  def planning_write_mcp_tools, do: @planning_write_mcp_tools

  @doc "Project-memory write tools (any authenticated key, enforced by the resource policy)."
  def memory_write_mcp_tools, do: @memory_write_mcp_tools

  @doc "Operator control-plane write tools (admin-gated by the FleetControl resource policy)."
  def operator_write_mcp_tools, do: @operator_write_mcp_tools

  @doc "Read-only tenant-DB query tools (admin-gated by the ProjectQuery resource policy)."
  def db_query_mcp_tools, do: @db_query_mcp_tools

  @doc "Incident post-mortem review write tools (contract-gated by the IncidentReview resource)."
  def review_mcp_tools, do: @review_mcp_tools

  @doc "The single gated dispatch primitive (B-544). Allow-list + approval-token enforced at the action."
  def dispatch_mcp_tools, do: @dispatch_mcp_tools

  @doc "The create-side proposal-authoring primitive (B-545). Classified server-side; never mints :approved."
  def propose_mcp_tools, do: @propose_mcp_tools

  @doc "The unbounded-finding backlog-filing primitive (B-226/B-227). Files a ticket only; deduped on {trigger_type, trigger_id}."
  def finding_mcp_tools, do: @finding_mcp_tools

  @doc "The advisory optimization-mission backlog-filing primitive. Files a ticket only; deduped on {trigger_type, trigger_id}."
  def mission_mcp_tools, do: @mission_mcp_tools

  @doc "Backlog claim tools (any authenticated key, enforced by the BacklogClaim resource policy)."
  def claim_mcp_tools, do: @claim_mcp_tools

  @doc "Inbox tools (B-5424): send a ticket, assign, accept, decline, withdraw. Decided by the ticket's policies."
  def inbox_mcp_tools, do: @inbox_mcp_tools

  @doc "Situation verdict tools (B-2482)."
  def verdict_mcp_tools, do: @verdict_mcp_tools

  @doc """
  The full set of tools the `/mcp` endpoint exposes: read-only observation, the
  role-gated planning writes, the project-memory writes, and the admin-gated
  operator control-plane writes. Write authorization is enforced by each
  resource's Ash policy, not by omission from this list.
  """
  def mcp_exposed_tools,
    do:
      @read_only_mcp_tools ++
        @planning_write_mcp_tools ++
        @memory_write_mcp_tools ++
        @operator_write_mcp_tools ++
        @db_query_mcp_tools ++
        @review_mcp_tools ++
        @dispatch_mcp_tools ++
        @propose_mcp_tools ++
        @finding_mcp_tools ++ @mission_mcp_tools ++ @claim_mcp_tools ++ @inbox_mcp_tools ++ @verdict_mcp_tools

  @doc "Known mutating tools that must stay unavailable to the agent MCP endpoint."
  def mutating_mcp_tools, do: @mutating_mcp_tools

  @doc "Approved proposal tools that the B-227 executor may dispatch."
  def executable_tools, do: @executable_tools

  @doc "Classify an MCP tool by the policy boundary that applies to it."
  def classify_mcp_tool(tool_name) when is_atom(tool_name) do
    cond do
      tool_name in @read_only_mcp_tools -> :observe
      tool_name in @planning_write_mcp_tools -> :write
      tool_name in @memory_write_mcp_tools -> :write
      tool_name in @operator_write_mcp_tools -> :write
      tool_name in @db_query_mcp_tools -> :db_query
      tool_name in @review_mcp_tools -> :review
      tool_name in @dispatch_mcp_tools -> :dispatch
      tool_name in @propose_mcp_tools -> :propose
      tool_name in @finding_mcp_tools -> :finding
      tool_name in @mission_mcp_tools -> :mission
      tool_name in @claim_mcp_tools -> :claim
      tool_name in @inbox_mcp_tools -> :inbox
      tool_name in @verdict_mcp_tools -> :verdict
      tool_name in @mutating_mcp_tools -> :forbidden
      true -> :unknown
    end
  end

  def classify_mcp_tool(tool_name) when is_binary(tool_name) do
    tool_name
    |> String.to_existing_atom()
    |> classify_mcp_tool()
  rescue
    ArgumentError -> :unknown
  end

  @doc "True only for MCP tools that are safe for read-only agent observation."
  def mcp_tool_allowed?(tool_name), do: classify_mcp_tool(tool_name) == :observe

  @doc "Return a deterministic policy result for a proposed agent action."
  def classify_proposal(tool_name) do
    case normalize_tool_name(tool_name) do
      {:ok, tool} when tool in @read_only_mcp_tools ->
        decision(:observe, :draft, false, "Read-only observation is allowed without approval.")

      {:ok, tool} when tool in @guarded_action_tools ->
        decision(
          :guarded,
          :awaiting_approval,
          true,
          "Guarded ops action requires admin approval."
        )

      {:ok, tool} when tool in @forbidden_action_tools ->
        decision(
          :destructive,
          :rejected,
          false,
          "Forbidden action cannot be approved or executed."
        )

      _ ->
        decision(
          :destructive,
          :rejected,
          false,
          "Unknown action is denied until explicitly classified."
        )
    end
  end

  @doc "True only when a proposal policy result can be approved by an admin."
  def approvable_proposal?(%{risk_level: :guarded, status: :awaiting_approval}), do: true
  def approvable_proposal?(_proposal), do: false

  @doc "True only for approved proposals in the initial low-risk executor allow-list."
  def executable_proposal?(%{tool_name: tool_name, status: :approved}) do
    case normalize_tool_name(tool_name) do
      {:ok, tool} -> tool in @executable_tools
      :error -> false
    end
  end

  def executable_proposal?(_proposal), do: false

  defp decision(risk_level, status, approval_required?, reason) do
    %{
      risk_level: risk_level,
      status: status,
      approval_required?: approval_required?,
      reason: reason
    }
  end

  defp normalize_tool_name(tool_name) when is_atom(tool_name), do: {:ok, tool_name}

  defp normalize_tool_name(tool_name) when is_binary(tool_name) do
    tool_name
    |> String.to_existing_atom()
    |> then(&{:ok, &1})
  rescue
    ArgumentError -> :error
  end
end

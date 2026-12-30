defmodule OpsCenter.Domain do
  @moduledoc false
  use Ash.Domain,
    otp_app: :ops_center,
    extensions: [AshAi, AshJsonApi.Domain]

  alias OpsCenter.Agent.MemoryEntry
  alias OpsCenter.ControlPlane.SshCertEntry
  alias OpsCenter.Domain.ActionDispatch
  alias OpsCenter.Domain.ActionProposalCreate
  alias OpsCenter.Domain.AdvisoryWaiver
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.AgentFindingFile
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertClaim
  alias OpsCenter.Domain.AlertDeferral
  alias OpsCenter.Domain.CronControl
  alias OpsCenter.Domain.Database
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.FleetStatus
  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Domain.IncidentReview
  alias OpsCenter.Domain.IndexReplicaState
  alias OpsCenter.Domain.LogFinding
  alias OpsCenter.Domain.MaintenancePlan
  alias OpsCenter.Domain.MaintenanceWindow
  alias OpsCenter.Domain.McpToolCall
  alias OpsCenter.Domain.Metric
  alias OpsCenter.Domain.OptimizationMissionFile
  alias OpsCenter.Domain.ProcessControl
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectNodeStatus
  alias OpsCenter.Domain.ProjectQuery
  alias OpsCenter.Domain.RebootWave
  alias OpsCenter.Domain.ReleaseChannel
  alias OpsCenter.Domain.RemediationCoverage
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.Vm
  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Situation
  alias OpsCenter.Insight.SituationDisposition
  alias OpsCenter.Insight.SituationNotification

  # B-2018: what a Project MCP tool returns. Every public attribute EXCEPT the
  # credentials (release_cookie: joins the Erlang cluster; discord_webhook_url:
  # posts as us) and the raw `config` (served redacted as `mcp_config`).
  # AshAi ignores `sensitive?`, so this allowlist is the guard;
  # test/ops_center_web/mcp_project_secrets_test.exs fails when a new public
  # attribute is neither listed here nor deliberately excluded.
  @mcp_project_fields [
    :system,
    :id,
    :name,
    # B-2493: situation-scoring importance (critical / standard / low). Not secret.
    :importance,
    # B-3236: internal | public — which traffic view the project gets. Not secret.
    :audience,
    :slug,
    :repo,
    :branch,
    :domain,
    :domains,
    :mission_group,
    # B-5423: the mission's ticket owner, a user id. Not secret.
    :ticket_owner_id,
    # B-5260: test/live environment and the live project's test slug.
    :environment,
    :environment_of,
    # B-57: a test project's APP_ENV name (nil = "staging").
    :app_environment_name,
    :database_name,
    :memory_mb,
    :disk_size_mb,
    :sidecar_path,
    :cpu_units,
    :health_path,
    :status,
    :composition,
    :target_servers,
    :playbook,
    :artifact_source_slug,
    :deploy_strategy,
    :health_check_strategy,
    :rollout_strategy,
    :port,
    :provisioned,
    # B-1: why provisioning failed or was refused; no secret value. Not secret.
    :provisioning_error,
    :provisioned_at,
    :vm_ip,
    :release_module,
    :release_name,
    :network_id,
    :cluster_bridge_name,
    :project_type,
    # B-4732: framework profile (phoenix/otp/laravel/php_plain/nextjs/
    # flask/static/custom). Not secret.
    :stack,
    :backend_release_name,
    :workspace_image_variant,
    :skip_env_regen,
    :use_cluster_ip,
    :agent_query_enabled,
    :discord_channel_id
  ]

  @doc "The Project attributes the MCP tools return (B-2018); `config` comes back as `mcp_config`."
  @spec mcp_project_fields() :: [atom()]
  def mcp_project_fields, do: @mcp_project_fields

  tools do
    # --- Deployment ---
    tool :list_projects, Project, :read,
      select: @mcp_project_fields,
      load: [:mcp_config],
      description:
        "List all projects with their status, deploy strategy, and configuration (config as `mcp_config`, secret-shaped values redacted; credentials are never returned)"

    tool :get_project_by_slug, Project, :by_slug,
      select: @mcp_project_fields,
      load: [:mcp_config],
      description: "Look up a project by its unique slug identifier (config as redacted `mcp_config`)"

    # --- Deploy / build state (B-320) ---
    # The legacy list_deployments/recent_deployments/active_deployments tools read
    # the dead `deployments` table (imperative-pipeline era — the declarative
    # reconciler never writes it, so they reported weeks-old phantoms). Retired in
    # favour of these, which read the real source of truth.
    tool :deployment_status, FleetStatus, :deploy_status,
      description:
        "Per (project, server): desired vs observed version, converged?, paused, health — what is deploying / diverged right now (reconciler source of truth: project_intents + replica_states)"

    tool :active_builds, FleetStatus, :active_builds,
      description:
        ~s{Build-pipeline state: every in-flight build (queued/building, any age — an old `building` row is a stuck build), plus builds that finished or failed within `since` (default "24h"; accepts "30m", "6h", "3d", "2w"). Per row: project, source_ref, status, artifact hash, a truncated `error` plus `error_truncated_bytes`. Widen `since` to hunt an older failure; full error text is in the app logs (get_vm_logs).}

    # B-2016: DORA change-failure rate (swaps + incidents + B-738 commit ranges).
    tool :change_failure_rate, FleetStatus, :change_failure_rate,
      description:
        "Change-failure rate per project over `days` (default 30): deploys vs failed deploys (rolled back, or a project incident within `window_hours`, default 24, after converging). Failures list their commit range, incidents, changed paths and tickets; top_failed_paths and top_failed_tickets show where failures concentrate. Args: project (optional), days, window_hours."

    tool :step_timing_stats, FleetStatus, :step_timing_stats,
      description:
        ~s{How long a project's builds (and, once B-2321 P2 lands, harness gates) take, per step: n, p50/p90/max ms over the most recent runs, plus `unaccounted` (run total minus the sum of its steps). Args: project (slug), kind ("build" | "gate", default "build"), days (default 30), last (most recent N runs, default 20), outcome ("ok" default, "failed", "timeout"), cold (default false). Step "total" is the whole run. (B-2321)}

    tool :cluster_status, FleetStatus, :cluster_status,
      description:
        "Postgres HA topology from Patroni: who is the leader, each member's role/state/lag, and the failover tags (nofailover/nosync/noloadbalance). Answers DB-health questions without sshing to the leader. (B-350)"

    # B-589: HAProxy backend health per host (live `show stat`). The routing
    # truth heartbeat can't prove — health:ok ≠ HAProxy-UP (B-359).
    tool :haproxy_backends, FleetStatus, :haproxy_backends,
      description:
        "HAProxy backend health per host from live `show stat`: per (server, backend, server-line) UP/DOWN/MAINT status, weight, check status + latency. Proves what is actually routable — heartbeat health:ok is not the same as HAProxy serving. (B-589)"

    # B-590: raw Firecracker inventory from kernel /proc truth — surfaces
    # adopted-but-unregistered VMs (e.g. chat-vm) that list_vms can't see.
    tool :running_vms, FleetStatus, :running_vms,
      description:
        "Raw Firecracker VM inventory from kernel truth (every `firecracker --id` process), including adopted-but-unregistered VMs and mid-swap VMs not yet heartbeating. Per VM: server, vm_name, pid, image, ip, matched project, registered, heartbeating. Complements list_vms (heartbeat-only). (B-590)"

    # --- Monitoring ---
    tool :list_servers, Server, :read, description: "List all servers with their status, IPs, and resource allocation"

    tool :drain_server, Server, :drain,
      description: "Drain a server to remove it from load balancing for maintenance Confirm with `list_servers`."

    tool :bring_server_online, Server, :bring_online,
      description: "Bring a drained/offline server back online Confirm with `list_servers`."

    # B-320: live VM set from heartbeat truth (replica_states), not the dead
    # consul `vms` table (every row a decommissioned several hosts VM).
    tool :list_vms, FleetStatus, :live_vms,
      description:
        "List the LIVE VMs across the fleet from heartbeat truth: per (project, server) the running version, health, IP, and last heartbeat"

    # B-340: the legacy start_vm/stop_vm/restart_vm tools (Vm resource) acted on
    # the dead consul `vms` table (every row a decommissioned several hosts VM) — a
    # no-op-or-error footgun. Retired here; the live VM-lifecycle operator surface
    # is FleetControl :recycle_vm (fusebox stop → reconciler self-heal). The Vm
    # resource itself stays for the legacy server/vm LiveViews.

    # --- Operator control-plane writes (B-340 / recurring manual ops) ---
    # The control-plane mutations that previously meant raw SQL / rpc on the
    # Patroni leader. Admin-gated by the FleetControl policy (exposed on /mcp like
    # the planning-store writes; a non-admin key is rejected at the action). Each
    # defers to the reconciler — never bypasses it.
    tool :repin_project, FleetControl, :repin_project,
      description:
        "Advance a project's pinned deploy version: set ProjectIntent.desired_version to a ready artifact (full hash or unique prefix) and let the reconciler converge. The 'advance the example_app_ingest pin' / manual-rollback move. Args: project, version. Watch it converge with `deployment_status`."

    tool :pin_role, FleetControl, :pin_role,
      description:
        ~s{Pin or unpin ONE role of a project so long-running work on that VM survives deploys while the other roles keep tracking main. `repin_project` is project-WIDE and would freeze customer-facing roles too; this is the surgical version. Args: project, role (the composition entry NAME — e.g. "compute", "ingest", "build" — not the role field), pinned (bool). Confirm with `deployment_status`; unpinning resumes convergence on the next reconcile.}

    # B-5108: add, provision and build a tenant project without an rpc shell.
    # Narrow on purpose: the raw create_project / update_project below stay
    # forbidden, because they accept internal fields (vm_ip, release_cookie).
    tool :add_project, FleetControl, :add_project,
      description:
        "Add a tenant project (admin): slug, name, repo (git URL), stack (phoenix|otp|laravel|php_plain|nextjs|flask|static), target_servers (registered names), optional branch (branch or tag, default main), port (default 4000), memory_mb, cpu_units, domain, environment (test|live, B-5260), app_environment_name (with test: APP_ENV name instead of staging, B-57). Then provision_project inside a break-glass window, then build_project. Verify with get_project_by_slug."

    # B-5260: test/live environments of one product (B-5259 design).
    # B-57: environment of an existing project; drives APP_ENV for laravel/php_plain.
    # B-39: a host's own internal-API credential, registered from its hash.
    tool :register_host_grant, FleetControl, :register_host_grant,
      description:
        "Seat a host's own internal-API credential from the SHA-256 hex of its token (admin, B-39). Never pass the token itself. The same hash again changes nothing; a new hash re-keys the seat and the old token stops working. Args: server, token_sha256. The host uses it once its role delivers the token; verify with host_facts (the host's reports keep arriving)."

    tool :set_project_environment, FleetControl, :set_project_environment,
      description:
        ~s{Mark an existing project test, live or neither (admin, B-57). For laravel/php_plain this sets APP_ENV: test runs as "staging" (or name), live and unset as "production"; the change rolls out through the normal config apply. Refused when it would break a test/live link (unlink_environments first). Args: project, environment ("test"|"live"|null), optional name (only with "test"). Verify with get_env (APP_ENV line) and get_project_by_slug.}

    tool :link_environments, FleetControl, :link_environments,
      description:
        "Link a test project and a live project of one product (admin, B-5260): one mission page for both; live runs test's builds (artifact_source_slug) with its version pinned, so it only moves on repin_project. Idempotent. Args: test, live (slugs). Verify with get_project_by_slug (environment, environment_of)."

    tool :unlink_environments, FleetControl, :unlink_environments,
      description:
        "Remove the link between a live project and its test project (admin, B-5260). Both keep their environment; live stops using test's builds and keeps its version pin. Args: live (slug). Verify with get_project_by_slug."

    tool :refresh_test_from_live, FleetControl, :refresh_test_from_live,
      description:
        "File an approval to refresh a test project's database from live, anonymised (admin, B-5264). Args: project (test or live slug of a linked pair). Refused unless the anonymisation rules of live's build cover every personal column. Test's data changes only after a person approves on /approvals. Verify the pair with get_project_by_slug."

    tool :promote_to_live, FleetControl, :promote_to_live,
      description:
        "File an approval to move a live project to a build its test project ran healthily (admin, B-5262). Args: project (live slug), version (optional hash or prefix; default test's newest). Refused for a build test never converged or when live lacks a secret test has. Live changes only after a person approves on /approvals. Verify with deployment_status."

    # B-5130: change VM resources without the forbidden raw update_project.
    tool :set_project_resources, FleetControl, :set_project_resources,
      description:
        "Change a project's VM resources (admin): project, and any of cpu_units (1..32), memory_mb (128..131072), disk_size_mb (512..262144, grow-only), sidecar_path (a host /dev/zvol/... device for the VM's /dev/vdb, or none; one project per device). The next VM start or swap uses them. Verify with get_project_by_slug."

    # B-67: a project's display name without the forbidden raw update_project.
    tool :rename_project, FleetControl, :rename_project,
      description:
        "Change a project's display name (admin or the project's owner): project (slug), name (trimmed, 1..100 characters). Only the name changes: no config hash recompute, no restart, no reconcile. Audited. Verify with get_project_by_slug."

    tool :provision_project, FleetControl, :provision_project,
      description:
        "Provision a project added with add_project (admin): database role + database, PgBouncer, cluster network, encrypted app secrets and bindings. Refused unless a break-glass window is open (PROVISIONING_BREAK_GLASS_UNTIL). Optional pg_extensions from an allowlist: vector, pg_trgm, citext, pgcrypto, hstore, uuid-ossp. Args: project, pg_extensions. Verify with get_project_by_slug (provisioned, vm_ip, network_id)."

    tool :setup_github, FleetControl, :setup_github,
      description:
        "Set up or check a project's GitHub integration through the connected GitHub account (admin, B-24): a read-only deploy key the build agent clones with, and the push webhook. Safe to run again. Args: project, optional rotate_key, prune_previous, webhook (default true). Keys added by hand are listed, never removed. Verify in the build agent logs: the next clone goes through git@github-<slug>:<owner>/<repo>. The get_env fp names the vault row and does not change on a rotation."

    tool :build_project, FleetControl, :build_project,
      description:
        "Queue a build of one commit through the webhook's intake (admin), for installs without a GitHub connection. Args: project, sha (full 40-hex), ref (branch or tag). Watch with active_builds, then repin_project/deployment_status."

    tool :pause_project, FleetControl, :pause_project,
      description:
        "Pause the reconciler for a project (no swaps / self-heal until resumed). Args: project. Confirm with `deployment_status` (`paused`)."

    tool :resume_project, FleetControl, :resume_project,
      description: "Resume the reconciler for a project. Args: project. Confirm with `deployment_status` (`paused`)."

    tool :reevaluate, FleetControl, :reevaluate,
      description:
        "Force an immediate reconciler re-evaluation of every (project, server) pair. Idempotent; use after a manual change or to nudge a stuck state. Watch the result with `deployment_status`."

    tool :recycle_vm, FleetControl, :recycle_vm,
      description:
        "Recycle a project's VM on one server: fusebox-stop the running VM, then trigger a reconciler re-evaluation to recreate it at desired_version. The stale / false-converged / crash-loop recovery (replaces the retired stop_vm/restart_vm). Args: project, server. Watch it come back with `deployment_status` / `list_vms`."

    # --- Env / config / secret-binding (B-389) ---
    # Three-tier model: Tier 3 plaintext behaviour config (set_config_key), Tier 2
    # boot/run secret MAPPINGS (set_binding — value stays encrypted, delivered via
    # the token-gated sealed bundle), Tier 1 the app's own cloaked API-key store
    # (never ops_center). Security is NEVER a plaintext env var — set_config_key
    # refuses secret-shaped values; set_secret carries no value at all.
    tool :regen_env, FleetControl, :regen_env,
      description:
        "Recompute a project's desired_config_hash so the reconciler runs a B-175-safe apply_config (the clean replacement for an SSH rpc of SyncIntent.sync_for_project). Omit `project` for all. Never writes an env file directly. Args: project (optional). Watch the resulting convergence with `deployment_status`."

    tool :set_config_key, FleetControl, :set_config_key,
      description:
        "Set ONE plaintext behaviour/role/toggle env var in Project.config (Tier 3, e.g. APP_CAPS=parse) + recompute the config hash. REFUSES a secret-shaped value (key/password/token/salt/credentialed URL) — secrets never go in plaintext env; use set_secret. Args: project, key, value. Verify with `get_env`."

    tool :delete_config_key, FleetControl, :delete_config_key,
      description:
        "Remove a plaintext key from Project.config (Tier 3) + recompute the config hash. Args: project, key. Verify with `get_env`."

    tool :set_binding, FleetControl, :set_binding,
      description:
        ~s{Map an env var to an ops_center-stored secret (Tier 2): env_key → (secret_service, secret_key). Takes NO secret value — only wires the mapping; the value stays encrypted. via="bundle" (default, token-gated sealed bundle at boot, off disk) or "env_file". Fires the config-hash recompute. Args: project, env_key, secret_service, secret_key, via (optional). Verify with `get_env`.}

    tool :remove_binding, FleetControl, :remove_binding,
      description:
        "Remove an env var's ContainerBinding on a project (Tier 2 mapping; the secret value is untouched) + recompute the config hash. Args: project, env_key. Verify with `get_env`. Verify with `get_env`."

    tool :set_secret, FleetControl, :stage_secret,
      description:
        "Provision a Tier-2 secret the RIGHT way. This tool has NO value parameter — a secret value can never pass through MCP. It stages the env→secret binding as INACTIVE (no deploy, no broken boot) and returns step-by-step UI guidance for a human to set the value in ops-center, then activate. Reach for this whenever tempted to put a key/password/token/salt into env config. Args: project, env_key, secret_service, secret_key, via (optional), purpose (optional). Verify the binding with `get_env` (the value itself is never readable)."

    # --- B-21: project crons (control plane runs them; MCP/UI is the source) ---
    tool :list_crons, CronControl, :list_crons,
      description:
        "List a project's crons: schedule + time zone, path, next run, last run and its status, flags (paused/public/secret binding). Args: project. Details per run with `cron_runs`."

    tool :cron_runs, CronControl, :cron_runs,
      description:
        "Recent runs of one project cron, newest first: slot, trigger (schedule/catch_up/manual), status, HTTP status, replica, duration, bounded error. Kept 30 days. Response bodies are never stored or logged (an app may echo personal data); the run's log line in VictoriaLogs (component:cron project:<slug> cron:<name>) has the same fields. Args: project, cron, limit (optional)."

    tool :set_cron, CronControl, :set_cron,
      description:
        "Create or update a project cron by name. The control plane sends `method path` to a healthy replica on each slot of `schedule` (in `timezone`), failing over only when the request never reached the app. The trigger secret is a REFERENCE: secret_env names one of the project's bindings (e.g. CRON_SECRET); never pass a value. Optional fields keep their value on update. Defaults: timezone Etc/UTC, method post, timeout_s 60, overlap skip, catch_up none, public false (edge refuses the path), alert_on_skip true (false: skipped slots raise no alert; a stopped scheduler or stuck run still does). Args: project, name, schedule, path, timezone, method, secret_env, auth_header, timeout_s, overlap, catch_up, catch_up_window_s, retry, paused, public, alert_on_skip. Verify with `list_crons`."

    tool :delete_cron, CronControl, :delete_cron,
      description: "Delete a project cron and its run history. Args: project, cron. Verify with `list_crons`."

    tool :run_cron_now, CronControl, :run_cron_now,
      description:
        "Queue one run of a project cron now (trigger manual), regardless of schedule or pause. Args: project, cron. Watch with `cron_runs`."

    tool :pause_cron, CronControl, :pause_cron,
      description:
        "Pause a project cron; its slots are skipped silently (no catch-up of the pause). Args: project, cron. Verify with `list_crons`."

    tool :resume_cron, CronControl, :resume_cron,
      description: "Resume a paused project cron from its next slot. Args: project, cron. Verify with `list_crons`."

    # B-46: declared background processes
    tool :list_processes, ProcessControl, :list_processes,
      description:
        "List a project's declared background processes (queue workers, Horizon, websocket servers, any long-running worker): argv, instances per replica, all/one replicas, and per server the latest state from the guest supervisor: running/declared, restarts, failures, flapping, last exit code. Process output is never collected. Args: project."

    tool :set_process, ProcessControl, :set_process,
      description:
        "Create or update a background process by name. Give argv as a LIST (never a shell string; no shell runs it) or queue_worker (Laravel queue:work fields: connection, queue, backoff, sleep, rest, timeout, tries, memory, max_time, max_jobs, force, wrapper). The guest supervisor runs it `processes` times per replica (replicas all) or on one replica fleet-wide (replicas one), restarts it, and counts a run as failed only when it exits non-zero or within start_seconds (a clean exit after --max-time is normal). On stop it sends stop_signal and waits stop_seconds before SIGKILL; stop_seconds must exceed the longest job. Optional fields keep their value on update. Defaults: working_dir /opt/app, processes 1, replicas all, start_seconds 1, stop_seconds 30, stop_signal TERM, run_user = the app's user (root refused). Args: project, name, argv | queue_worker, run_user, working_dir, processes, replicas, start_seconds, stop_seconds, stop_signal, paused. Verify with `list_processes`."

    tool :delete_process, ProcessControl, :delete_process,
      description:
        "Delete a background process; replicas stop it gracefully within a minute; verify with `list_processes`. Args: project, process."

    tool :restart_process, ProcessControl, :restart_process,
      description:
        "Restart a background process gracefully on every replica that runs it (stop_signal, stop_seconds, then start). Not needed after a deploy: new VMs start fresh. Verify with `list_processes`. Args: project, process."

    tool :pause_process, ProcessControl, :pause_process,
      description:
        "Stop a background process on every replica, gracefully, until resume_process; verify with `list_processes`. Args: project, process."

    tool :resume_process, ProcessControl, :resume_process,
      description: "Start a paused background process again; verify with `list_processes`. Args: project, process."

    tool :get_env, FleetControl, :get_env,
      description:
        "Render a project's effective env surface to review a change: Tier-3 plaintext Project.config (shown in full) + Tier-2 secret bindings (env_key → service/key, via, active/staged) with secret values FINGERPRINTED, never decrypted. Admin-gated read. Args: project, server (optional)."

    # B-320: VM/app logs now live in VictoriaLogs (unified-logging); query VL
    # fleet-wide instead of the dead vms table.
    tool :get_vm_logs, FleetStatus, :vm_logs,
      description:
        "Recent app log lines for ONE project from VictoriaLogs (queried fleet-wide). For host units (patroni, haproxy, fusebox, kernel, …), a single server, or anything beyond one project, use get_logs."

    # B-1740: the general log surface — host units + VM app logs, fleet-wide
    # or one server — and discovery of what is logging where.
    tool :get_logs, FleetStatus, :logs
    tool :list_log_sources, FleetStatus, :log_sources

    tool :list_health_checks, HealthCheck, :read,
      description:
        "List all health checks with their current status. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :active_alerts, Alert, :active,
      description:
        "Get all currently active alerts (service down, high resource usage, etc.) Optional `input`: `project` (slug — alerts it owns or is affected by), `owned_only` (true = only alerts that project owns: an agent's work batch), `category` (availability | deploy | capacity | database | dependencies | host_updates | security | application | platform). Each alert carries `category` and `project_id`. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :recent_alerts, Alert, :recent,
      description:
        "Get recent alerts including resolved ones. Optional `input`: `project` (slug — alerts it owns or is affected by), `owned_only` (true = only alerts that project owns: an agent's work batch), `category` (availability | deploy | capacity | database | dependencies | host_updates | security | application | platform). Each alert carries `category` and `project_id`. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :resolve_alert, Alert, :resolve, description: "Resolve an active alert Confirm with `active_alerts`."

    tool :acknowledge_alert, Alert, :acknowledge,
      description:
        "Mute a TRIAGED alert until a deadline, recording why (B-1538). Use this — not `resolve_alert` — when the condition is still true but the verdict is 'seen, accepted, ask me again later': a vulnerability blocked by upstream bounds, a deliberate version pin, a distro unit we are not going to declare. `resolve_alert` claims the problem is GONE and the next rule tick will simply re-raise it. Args: `id` (the alert id from `active_alerts`), `acknowledged_until` (ISO-8601 UTC; must be in the future and within 7 days — the same ceiling `AlertSuppression` uses, so a standing accepted risk is re-confirmed rather than forgotten), and `ack_reason` — REQUIRED past 30 minutes, and it should name the ticket that decided it (e.g. \"B-1429: build_agent needs nothing; blog + other_app moved to Bandit\"). The alert leaves `active_alerts` and stops notifying for the window, then returns on its own when the deadline passes — nothing has to remember to un-mute it. Admin-gated. List what is currently muted with `acknowledged_alerts`; put one back early with `clear_alert_ack`."

    tool :extend_alert_ack, Alert, :extend_ack,
      description:
        "Push an existing acknowledgement's deadline out. Args: `id`, `acknowledged_until`, optional `ack_reason` (omit it to keep the reason already recorded). Same bounds as `acknowledge_alert`. Confirm with `acknowledged_alerts`."

    tool :clear_alert_ack, Alert, :clear_ack,
      description:
        "Drop an acknowledgement early and put the alert back on the board immediately. Args: `id`. Use when the accepted-risk verdict changed before its deadline. Find the id in `acknowledged_alerts`; confirm the alert is back with `active_alerts`."

    # B-2828 (H9-P3): the AGENT channel of the H9 design — coder sessions reach
    # hosts as ops-agent with a SHORT-LIVED cert instead of long-lived host
    # credentials. Args: pubkey (a freshly generated ed25519 public key line),
    # optional identity (the run/session — audited), optional ttl_seconds
    # (default 3600, cap 14400). Returns usage instructions + the cert body:
    # save it as <your_key>-cert.pub next to the private key and
    # `ssh -p <ssh_port> -i <your_key> ops-agent@<host>` (NOPASSWD sudo). The
    # principal is always ops-agent; root and human accounts are unreachable
    # from a minted cert, and the credential dies at expiry.
    tool :mint_host_ssh_cert, SshCertEntry, :mint,
      description:
        "Mint a short-lived host-SSH certificate for the ops-agent principal (pubkey in, OpenSSH user cert out, TTL <= 4h). Observation path: every mint is recorded by the SshCertSigner audit log (VictoriaLogs, service ops_center) — there is no cert-list read tool."

    tool :waive_advisory, AdvisoryWaiver, :waive,
      description:
        "Record that a dependency advisory does NOT affect us, so `dep_vulnerable` stops raising it (use this instead of re-acking the alert every week). Args: `package_name`, `advisory_id` (as the alert's `ghsa_id` shows it, e.g. EEF-CVE-2026-95105), optional `project_slug` (omit for every project), `reason` (required, min 10 chars: WHY it does not apply, e.g. 'every app uses Cloak AES.GCM; the advisory is AES.CTR only'), and `review_by` (ISO date, in the future and within 180 days; the waiver lapses then and the alert returns). The next daily dependency sweep resolves the alert. Also works for VENDOR advisories (`vendor_artifact_stale`, axis advisory): use the artifact name as `package_name` (e.g. `firecracker`) and omit `project_slug`, after reading the advisory's range against our pin. Also records a decision to STAY on a major (`major_version_available`): `package_name` = the package (e.g. `postgresql`), `advisory_id` = `major-<newest>` (e.g. `major-18`). Admin-gated. List waivers with `advisory_waivers`."

    tool :advisory_waivers, AdvisoryWaiver, :active,
      description:
        "List the active advisory waivers (advisories recorded as not affecting us, soonest review first) with reason and review date. Waived advisories never reach `active_alerts`, so this is the only place to review them."

    tool :defer_alert, AlertDeferral, :defer,
      description:
        "B-3224: record a HUMAN decision to live with a human-owned alert until a review date, instead of re-acking it every 7 days forever. Args: `alert_type` (e.g. major_version_available, disk_pressure), `scope_key` (the alert's service_name), `decision` (required, min 10 chars: what was decided, e.g. 'stay on PostgreSQL 17 until the migration in Q1'), `owner` (who owns the decision), `review_by` (ISO date, future, within 365 days), optional `backlog_ticket` (B-NNN). While active the alert is deferred, not acked; it resurfaces at review_by. Admin-gated. Review with `list_deferrals`."

    tool :list_deferrals, AlertDeferral, :active,
      description:
        "B-3224: list active alert deferrals (decision, owner, review date, linked ticket), soonest review first. A deferred alert is not active work and not an ack; it comes back on its review date."

    tool :alert_work_batch, AlertClaim, :work_batch,
      description:
        "B-2318. One unit of agent work: every OPEN alert a project OWNS in one category (e.g. all `dependencies` alerts for other_app — one upgrade PR), with full metadata (package, versions, advisory ids), plus the live claims on the batch. Use this instead of paging `active_alerts`. Args (under `input`): `project` (slug), `category` (availability | deploy | capacity | database | dependencies | host_updates | security | application | platform). Each alert has `arrived_after_claim`. Claim the batch with `claim_alert_batch` before working it."

    tool :claim_alert_batch, AlertClaim, :claim_batch,
      description:
        "B-2318. Claim a {project, category} alert batch you are about to fix. Advisory lease (default 12 h, renew by re-claiming from the same agent+host), NEVER refused: a second claimant gets forked=true plus the other claimants — read that before duplicating work. While the claim is live the batch's alerts stay on the board but do NOT notify humans. Args (under `input`): `project`, `category`, `agent`, `host`; optional `branch`, `note`, `lease_hours`. Returns the verdict plus the batch (same shape as `alert_work_batch`). Release with `release_alert_batch` when done; see the live claims with `list_alert_claims`."

    tool :release_alert_batch, AlertClaim, :release_batch,
      description:
        "B-2318. Release your claim on a {project, category} alert batch (fixed, handed over, or abandoned). Notifications for anything still open resume. Args (under `input`): `project`, `category`, `agent`, `host`; optional `note`. Returns `still_open` — alerts the monitoring loop has not yet resolved (a fix resolves them on its next evaluation, which for dependency alerts is the daily sweep). Confirm with `list_alert_claims`."

    tool :list_alert_claims, AlertClaim, :live,
      load: [:project_slug],
      description:
        "B-2318. The live alert-batch claims (who is working which {project, category}), newest first. Optional `input`: `project`, `category`."

    tool :acknowledged_alerts, Alert, :acknowledged,
      description:
        "List alerts currently MUTED by an operator — soonest expiry first — with the reason and the deadline. These are deliberately absent from `active_alerts`, so this is the only place they can be reviewed; read it before concluding the board is clean. Optional `input`: `project` (slug — alerts it owns or is affected by), `owned_only` (true = only alerts that project owns: an agent's work batch), `category` (availability | deploy | capacity | database | dependencies | host_updates | security | application | platform). Each alert carries `category` and `project_id`. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :query_metrics, Metric, :time_range,
      description:
        "Query metrics within a time range, optionally filtered by metric type (cpu, memory, disk, swap, load, network, request_rate). Resolution depends on age (B-2567): host rows are recorded once a minute; rows OLDER THAN 7 DAYS are hourly rollups, one per series per hour, with `labels.rollup = \"hour\"`, `value` the hour's average, `labels.samples` the sample count and `labels.max` the hour's maximum. Retention is 30 days. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    # B-2479: the read side of log findings. Until now the only agent tool that
    # touched them was the executable `attach_log_finding_diagnosis`.
    tool :list_log_findings, LogFinding, :active,
      description:
        "List OPEN log-analysis findings (status new or acknowledged), newest first: rule_name, scope_key (the service or host the logs came from), severity, category, project_id, message, detected_at, metadata (the rule's numbers, e.g. a spike ratio) and agent_context (a formatted diagnosis with evidence lines). These are the log-derived observations behind connection_failure / error_rate_spike alerts; a non-critical finding has NO alert, so this is the only place it shows. Filter with `filter` (e.g. rule_name, scope_key, project_id, severity). Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    # B-2481 (agentic-soc): the shadow situation queue. Read-only; nothing here
    # changes alert severity, notification, routing or approval.
    tool :situations, Situation, :ranked,
      description:
        "The correlated SITUATION queue (B-2480/B-2481, shadow): open and investigating situations, most important first (score desc). A situation groups open alerts a rule linked — same_advisory (one advisory across N projects), host_fanout (a degraded host + symptoms on projects it hosts), or single (an ungrouped alert). Each row: id, key (stable `<rule>:<root entity refs>`), rule, rules, status, score (0-100), band (P1..P4), scorer_version, title, root_entities, entities, projects, blast_radius (project count), member_count, first_seen_at, last_seen_at, disposition, ownership (B-2493: in_flight | stalled | needs_human | acked | unowned, from live claims / proposals / ops-agent findings / acks; acked ×0.3 and in_flight ×0.6 are discounted in the score, stalled and needs_human are not) and ownership_evidence (the claim / proposal / finding ids that decided it). Filter with `filter` (e.g. band, rule, status, ownership). Drill in with `get_situation`. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :get_situation, Situation, :get_situation,
      description:
        "One situation's evidence bundle. Input: `id`. Returns the `situations` row fields plus `members` (signal rows {id, kind, source_ref, entities, facts, observed_at} — cite these ids), `evidence_edges` ({rule, from, to, numbers}; from/to are `alerts:<id>`, matching a member's source_ref), `factors` (the score breakdown: {name, value, weight, contribution}), `neighbourhood` (graph neighbours of the root entities) and `recent_changes` (change signals in the last 24 h on the root entities or their neighbourhood)."

    # B-2482: the one write on the situation queue. Re-checks citations server-side;
    # mode "shadow" (default) changes no status. Never touches an alert.
    tool :record_disposition, SituationDisposition, :record_disposition,
      description:
        ~s{Record a verdict on a situation (B-2482). Input: situation_id, verdict (true_positive | noise | duplicate | known | benign_change), root_entity (one of the situation's entities or graph neighbours, e.g. `server:server4`), cited_signal_ids (≥1 signal ids taken from get_situation's members or recent_changes — anything else is rejected), optional note, optional mode ("shadow" default | "live"). shadow: appended to the situation's verdict history and shown as shadow_disposition; status unchanged. live: also sets disposition and moves the status (true_positive → investigating, otherwise → dismissed). Situations are shadow output: no mode changes an alert, a notification, routing or approval.}

    # B-2620: read-only. The P3 shadow comparison (B-2482) and P4 calibration
    # (B-2483) read this.
    tool :disposition_agreement, SituationDisposition, :disposition_agreement,
      description:
        "How often sage's SHADOW verdicts agree with the owner's LIVE ones (B-2620). Input: optional `days` (default 14, max 90). For every situation with both verdicts in the window, the latest of each is compared. Returns pairs, agree, rate, by_rule (per correlator rule: pairs/agree/rate), by_verdict (per OWNER verdict: pairs, agree, sage_said = what sage said instead), disagreements (situation_id, key, title, rule, shadow and live {verdict, note, by, at}), owner_labels (situations the owner labelled) and shadow_only (labelled by sage, not yet by the owner). Read-only."

    # B-2621 part 2: read-only.
    tool :situation_notification_shadow, SituationNotification, :shadow_report,
      description:
        "The shadow week for situation-based notifications (B-2621). Input: optional `days` (default 7, max 30). per_day: what the per-alert path actually SENT (alert_notifications rows) next to what the situation path WOULD have sent (P1 pages + P2 notifies, plus one digest message on a day with any P3/P4 digest line). incidents: for each known incident (Insight.Replay.Incidents) in the window, whether each path reached it: both / alert_path_only / situation_path_only / neither. Nothing on the situation path is delivered; switching authority is the owner's call. Read-only."

    tool :entity_timeline, Signal, :entity_timeline,
      description:
        "Every signal about one entity, newest first (max 200). Input: `entity` — a typed ref such as `project:blog`, `server:server5`, `package:ash@3.37.1`, `advisory:EEF-CVE-2026-96581` — and optional `since` (ISO8601; default 7 days ago). Signals: alert_fired / alert_resolved (with episode duration), log_finding, change."

    tool :plan_host_maintenance, MaintenancePlan, :plan_host,
      description:
        ~s{B-1539. Compute the maintenance plan for ONE host: which rung it actually needs (restart_units / apply_updates / reboot_host / review_config / converged), in what order, what must be true first, and what goes down while it happens. READ-ONLY — it plans and never acts. Steps with a dispatch path report `implemented: true` (B-1567: `restart_units` executes through an approved `restart_host_unit` proposal; B-1571: `apply_updates` through `apply_host_updates` with an explicit package list and a pre-apt ZFS snapshot; each step's implemented_note says how); the rest name the slice that will add one. Use it before scheduling host work: the `host_updates_pending` alert says "schedule a drain and bounce" for every case because one rule covers them all, while this distinguishes "needs one systemctl restart" from "needs a kernel reboot" — usually the difference between a 30-second fix and a maintenance window. Returns `rung`, `actionable`, `why`, `observation` (fact ages + freshness), `pending`, `blockers` (non-empty means NOT actionable), `cautions` (single-homed services, in-flight builds, pinned-VM config loss), `human_prerequisites` (steps an agent must never perform, e.g. the nftables role and Patroni switchover) and `steps`. Args: `server`. For the whole fleet in a safe order use `plan_fleet_maintenance`; the underlying facts are in `host_facts`.}

    tool :plan_fleet_maintenance, MaintenancePlan, :plan_fleet,
      description:
        "B-1539. Compute maintenance plans for EVERY host and order them safely. READ-ONLY. The ordering is a constraint set, not a preference: hosts needing nothing are omitted, blocked hosts are separated out (owed a decision, not a slot in the queue), the Patroni leader goes last, compute hosts are serialised against each other (both carry every project and DNS round-robins, so losing both is 100% down rather than 50%), and otherwise the cheapest rung goes first so a fleet of pending unit restarts clears without booking a reboot window. `concurrency` is 1 and is stated rather than assumed — one host in maintenance at a time, fleet-wide. Returns `order` (server names in sequence), `plans`, `blocked` and `converged`. Drill into one host with `plan_host_maintenance`."

    # B-3042 (B-3041 slice 2): the fleet reboot wave as ONE agent call.
    tool :start_reboot_wave, RebootWave, :start,
      description:
        "B-3041. Start or resume a fleet REBOOT WAVE in one call — the wave computes its own hosts, order and preconditions; never pick hosts yourself. `dry_run: true` (default) runs every precondition for every host owing a kernel reboot and records per-host verdicts; nothing reboots. `dry_run: false` runs the real wave: one host at a time in fleet order (Patroni leader last, compute hosts serialised; the leader is switched over in code — streaming lag-0 candidate, never nofailover, verified by majority view — right after its reboot is approved), each verified (new kernel running, fleet lease released) before the next; any failed assertion ABORTS the wave with a durable reason. Real reboots still need their proposal approved on /approvals. Idempotent: an active wave is resumed, a finished wave for the same kernel targets is a no-op, so it is safe to call on every tick. `vm` hosts (no fusebox) are listed as excluded with the human recipe. Returns `outcome` (started / resumed / already_done / recent_dry_run / nothing_to_reboot / refused), `reason` on refusal, and `wave`. Read progress with `reboot_wave_status`."

    tool :release_channel_status, ReleaseChannel, :status,
      description:
        "B-4874. The platform release channel: channel (off/stable/candidate), mode (notify/approve/auto), rollout window (UTC), paused state and reason, the fingerprints of the keys this installation trusts for release tags, the last tag check, and the last five releases with state (discovered/building/ready/awaiting_approval/rolling_out/done/rejected/failed/rolled_back/superseded), per-project steps and events. READ-ONLY."

    tool :set_release_channel, ReleaseChannel, :set_channel,
      description:
        "B-4874. Admin: change the release channel (off/stable/candidate), mode (notify/approve/auto) or rollout window (window_days ISO 1-7, window_start_hour/window_end_hour UTC). Omitted args stay. The channel cannot leave off before the install playbook has set the release signers. Confirm with `release_channel_status`."

    tool :resume_release_channel, ReleaseChannel, :resume_channel,
      description:
        "B-4874. Admin: resume a release channel that paused after a failed, refused or rolled-back release. Read `release_channel_status` first: the pause reason says what went wrong."

    tool :check_release_channel, ReleaseChannel, :check_now,
      description:
        "B-5134. Admin: look for a new signed platform release now instead of waiting for the next automatic check (every 10 minutes). Returns `check` (outcome found/nothing_new/off/paused/rolling_out/error, `version` when found, `detail`, `next_check_at`) and the full `status` as `release_channel_status` gives it. A found release still builds, verifies and, in approve mode, waits on /approvals."

    tool :reboot_wave_status, RebootWave, :status,
      description:
        "B-3041. The current or most recent reboot wave: id, status (active / completed / aborted), dry_run, per-host state (pending / awaiting_approval / verifying / done / excluded / passed / refused / aborted) with each host's reason, the abort reason, and the event log. READ-ONLY — read it to REPORT status; never act on intermediate state."

    tool :remediation_coverage, RemediationCoverage, :coverage,
      description:
        "B-1610. Who remediates each alert type: `converger` (a deterministic self-heal already fixes it), `agent` (the infrastructure agent, through the named executable `action`), `human` (by policy — security tier, majors, logins, capacity) or `gap` (a human today only because no fenced agent primitive exists; the `note` names the missing piece). READ-ONLY. Returns `counts` per owner and `rules` [{alert_type, owner, action, note}]. Every active alert also carries this as `metadata.remediation`."

    tool :host_facts, HostFact, :latest,
      description:
        "Per-server host STORAGE facts the liveness heartbeat hides (B-434): every zpool (size/alloc/free/cap%/health), per-dataset used/available/quota/refreservation/usedbysnapshots (the reservation-exhaustion + snapshot-leak tells), per-mount df (meili/scratch/rootfs), and meili snapshot usage. Plus derived scalars worst_pool_cap_pct / meili_mount_pct / meili_snapshot_count / meili_usedbysnapshots_bytes. One current row per server (~60s fresh via the fusebox host-facts pump). Answers meili-disk-full and ZFS-snapshot-bloat without SSH. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :index_state, IndexReplicaState, :read,
      description:
        "Per-node Meilisearch index state (B-435): doc_count, is_indexing, meili_role (primary/replica/standalone), received_hwm / adopted_hwm (the ZFS replication watermarks — received minus adopted = replica lag), facet_digest. Answers 'is the search index converged across nodes / still indexing / is a replica lagging' without SSH or a direct :7701 query. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :list_databases, Database, :read,
      description:
        "Per-database catalog from the Postgres monitor (B-435): name, owner, size_mb, connection_count / max_connections, pgbouncer_cl_waiting, replication_lag_seconds, status, last_backup_at. Answers 'which DB is largest / connection-pressured / replication-lagging / overdue for backup' without SSH. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    # B-528: read-only SQL query against a tenant project's DB, addressed by slug.
    # Enforced read-only at the Postgres layer (the <slug>_ro role + read-only
    # txn); this tool is the guard/entrypoint. Admin-gated by the ProjectQuery
    # policy; only Project.agent_query_enabled projects are reachable.
    tool :run_project_query, ProjectQuery, :run_project_query,
      description:
        "Run a READ-ONLY SQL query (SELECT / WITH…SELECT / EXPLAIN) against a project's own database, addressed by slug. Only projects an operator has enabled are reachable; ops_center's DB is never queryable. Runs as a restricted read-only role in a read-only transaction with a 5s timeout; result capped (default 100 rows, max 1000). Returns {columns, rows, row_count, truncated} or {error}. For ad-hoc inspection of a project's data — writes are rejected by the database. Args: project, sql, params (optional), limit (optional)."

    tool :project_node_status, ProjectNodeStatus, :latest,
      description:
        "Health of off-mesh project NODES that can't ride the heartbeat, reported by their owning project. Per node: needs_login, last_success_at, last_run_at, consecutive_failures, last_error, reported_at (stale = the reporter/scraper went dark). Answers 'is a node stuck / needing re-login' without SSH. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    # --- Incidents (B-289: planning-store visibility) ---
    tool :list_incidents, Incident, :read,
      description:
        "List post-incident review records (draft/published/discarded) with MTTR and severity. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :unreviewed_incidents, Incident, :unreviewed,
      description:
        "List incident drafts awaiting operator review, newest first. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    tool :incident_review_queue, Incident, :review_queue,
      description:
        ~s[The post-mortem review queue as one row per SERIES (rule + scope), worst-first by live draft count. 208 alerts produced 1,064 draft rows because every resolve was its own incident; this tool answers "which stories have not been written yet" instead. Each row: series_key, rule_module, rule (short name), scope_key, project_slug, category, severity_peak, draft_count, episode_count, first/last_opened_at, primary_incident_id (the draft a write-up should land on), anchor_id, state (unwritten|published|dismissed), recurrence_count, last_recurred_at. Args: limit (default 10, max 25), cursor (pass the previous `next_cursor`), min_drafts, rule (full module or short name), project (slug), category, since ("24h", "7d"), include_anchored (default false — recurrences do not re-enter the queue). Returns {rows, returned, limit, has_more, next_cursor, remaining_series, remaining_drafts, ungrouped_drafts}. Cursor paging is keyset `(draft_count, series_key)`; a series whose count moves mid-walk can reappear or be skipped, so multi-page callers de-dupe by `series_key`. Drafts whose alert had no rule module cannot be grouped and are counted in ungrouped_drafts, not guessed into a series. Follow with `incident_series_detail` for one series' episode history.]

    tool :incident_series_detail, Incident, :series_detail,
      description:
        "One incident SERIES: identity, anchor state (unwritten|published|dismissed), anchor_id, recurrence_count, and the newest `limit` episodes (default 20, max 50) newest-first with opened/resolved, MTTR, severity, category, draft_markdown_bytes (never the markdown of every episode), discarded_reason/superseded_by_id, and alert-notification fired/resolved counts for the episode window. Also returns primary_incident_id and that episode's primary_draft_markdown — the one body the reviewer actually needs to write the timeline. Use the series_key from `incident_review_queue`."

    # --- Incident review write (2026-12-10) ---
    # The write side of the queue: publish/shadow-review/dismiss one SERIES and
    # file its follow-ups. Deliberately NOT a generic Incident update — the
    # contract (stale-group refusal, one anchor per series, template validation,
    # bounded follow-up taxonomy) lives in OpsCenter.Domain.IncidentReview.
    tool :record_incident_review, IncidentReview, :record,
      description:
        ~s[Record the post-mortem review of ONE incident series (the write side of `incident_review_queue`). Pass the queue row's series_key, primary_incident_id and expected_draft_count; choose outcome "incident" (supply full template `markdown`) or "no_incident" (supply dismiss_reason; at Gate A this lands as a pending dismissal a human confirms). `publish` defaults to false: the write-up lands on the draft for a human to publish (Gate A); publish=true publishes directly (Gate B) and is refused server-side until 10 consecutive shadow reviews have been human-published unedited. In every outcome the series' other live drafts are superseded — one story per series. Refuses on a stale draft count, an existing anchor, or an unpublished agent review newer than the primary. Follow-ups (0–4; ≥1 for no_incident) are typed code_fix | environment | agent_guidance | detection, filed as family "ops-incident-followups" with repo/complexity/impact for the janitor; cite an open ticket with `existing_number` instead of filing. Returns {status, incident_id, series_key, published_at, reviewed_by_kind, siblings_discarded, follow_ups, deduplicated}; verify with `incident_series_detail` and `get_backlog_item`.]

    # --- Project Setup ---
    tool :create_project, Project, :create,
      select: @mcp_project_fields,
      load: [:mcp_config],
      description: "Create a new project with name, slug, repo, domain, and configuration"

    tool :update_project, Project, :update,
      select: @mcp_project_fields,
      load: [:mcp_config],
      description: "Update an existing project's configuration"

    # --- Project memory (B-244/B-245) ---
    # Per-project, cross-team agent memory over Recollect. Read + write are open
    # to any authenticated key (enforced by the MemoryEntry Ash policy), so a
    # coding agent working in a repo can pull project context and write learnings.
    tool :search_memory, MemoryEntry, :search,
      description:
        "Retrieve relevant memories for a project (plus the shared cross-team pool). Args: project (slug or \"shared\"), query, optional limit."

    tool :remember_memory, MemoryEntry, :remember,
      description:
        "Store a durable memory for a project (or \"shared\"). Args: project, content, optional tags + agent. Secret-bearing content is rejected. Read memories back with `search_memory`."

    tool :stage_memory, MemoryEntry, :stage,
      description:
        "Stage a raw note for a project into the fleet-wide buffer (the scheduled sleep distills it). Bulk-import path for remote clients. Args: project, content, optional importance/tags/agent/node_id. Staged notes are distilled by the scheduled sleep before they appear in `search_memory` — a stage is not immediately readable."

    # --- Gated infra-mutation primitive (B-544 / OC-C) ---
    # The single, deterministic, allow-list + approval-token-gated path by which
    # the ops agent can cause a mutation. NOT a reconciler bypass: it only
    # dispatches an already-approved AgentActionProposal from the B-227 proven-safe
    # set, re-validated server-side by OpsCenter.Domain.ActionDispatch.
    tool :dispatch_approved_action, ActionDispatch, :dispatch,
      description:
        "Dispatch a human-APPROVED, allow-listed operational action (acknowledge_alert / extend_alert_ack / attach_log_finding_diagnosis / restart_host_unit / apply_host_updates / rebuild_guest_image / recycle_vm — each fenced server-side at dispatch) — the agent's ONLY path to an ops_center mutation. Pass proposal_id (the id of an operator-approved AgentActionProposal); ops_center re-validates the approval + allow-list server-side, executes the bounded action, and records the outcome. Reconciler-owned actions (version pins, pause/resume, secrets, ansible, ssh, raw fusebox) are impossible here; recycle_vm (args: project, server) only stops one VM so the reconciler recreates it at the unchanged desired_version. Args: proposal_id, optional expected_tool. Find the approved proposal_id with `list_action_proposals`."

    # --- Create-side proposal authoring (B-545 / OC create-side mirror) ---
    # The mirror of dispatch_approved_action: the agent AUTHORS an
    # AgentActionProposal here; ops_center classifies it server-side (guarded →
    # awaiting_approval, observe → draft, forbidden/unknown → rejected) and never
    # mints :approved. A human approves it (existing /agent flow), then the agent
    # dispatches it. Writes a proposal only — never infra. See
    # OpsCenter.Domain.ActionProposalCreate.
    # B-805: the read side of the propose → approve → dispatch loop. Scoped by
    # authorization, not by an argument: an admin sees every proposal, any other
    # authenticated caller sees only the ones it authored.
    # B-800: the read path for the MCP call audit — this ticket must not itself
    # become a write-only surface (B-799's lesson).
    tool :mcp_tool_usage, McpToolCall, :usage,
      description:
        "Per-tool MCP usage over the last `since_days` days (default 7): calls, errors, error classes, median/max response bytes, median duration, last called. Answers which tools agents actually use, which they get wrong, and which return the largest payloads. A tool missing from the result was never called in the window — that absence is a finding too. Read-only."

    tool :list_action_proposals, AgentActionProposal, :visible,
      description:
        "List operational-action proposals you have authored (an admin key sees all of them), newest first, with an optional `status` facet: draft, awaiting_approval, approved, executing, rejected, executed, failed, superseded. This is how you find out whether a human approved a proposal you filed with `create_action_proposal` — poll `status: \"approved\"` and then call `dispatch_approved_action` with the proposal_id. Read-only. Returns at most `limit` rows (default 25, AshAi's cap) — pass `limit`/`offset` to page; a full page may mean there is more."

    # --- The human decision over MCP (B-1570) ---
    # The approval surface moved to the coding-agent dashboard (/approvals): the
    # /agent LiveView is gone (B-1169) and the XMPP bridge before it (B-1063),
    # so these two are the ONLY remaining path from awaiting_approval to a
    # decision. Thin exposures of the existing :approve/:reject actions — the
    # state machine, the non-blank-reason requirement, and the admin gate
    # (AgentActionProposal policy: updates are platform_role == :admin) all
    # live on the resource, unchanged. dispatch_approved_action re-validates
    # the approval server-side at dispatch time; an MCP approval is a
    # transport, not a grant.
    tool :approve_action_proposal, AgentActionProposal, :approve,
      description:
        "Approve an awaiting_approval AgentActionProposal — the human half of the propose → approve → dispatch loop (B-1570). ADMIN only, enforced by the AgentActionProposal policy: an agent key can never approve its own proposal. Args: `id` (the proposal id from `list_action_proposals`), `input.approval_reason` (REQUIRED, stamped on the record — dispatch_approved_action refuses an approval without one; name the deciding human and ticket). Only a guarded proposal in awaiting_approval is approvable. The approval is dispatchable for 24h — confirm with `list_action_proposals` (status: \"approved\"), then execute with `dispatch_approved_action`."

    tool :reject_action_proposal, AgentActionProposal, :reject,
      description:
        "Reject an AgentActionProposal with a recorded rationale — ADMIN only, enforced by the AgentActionProposal policy. Args: `id`, `input.approval_reason` (REQUIRED — why the action is wrong, unsafe, or unneeded; stamped on the record). Executed/failed proposals cannot be rejected. Confirm with `list_action_proposals` (status: \"rejected\"). Note that re-proposing the same {trigger_type, trigger_id, tool_name} dedups to the rejected record, so a materially different proposal needs a materially different trigger or tool."

    tool :create_action_proposal, ActionProposalCreate, :propose,
      description:
        "Author an operational-action proposal for a human to approve, then dispatch via dispatch_approved_action. ops_center classifies it server-side: a guarded action lands awaiting approval, a read-only observation as a draft, a forbidden/unknown/reconciler-owned action is rejected — the AUTHOR can never approve. The one exception is B-1611 graduation: in AGENT_AUTO_APPROVE_MODE=authoritative a guarded tool an operator LISTED in AGENT_AUTO_APPROVE_TOOLS is approved by policy (re-checked at dispatch); in shadow (default) `policy_result.auto_approve` shows the would-be verdict and the tool's 30-day executed/failed record. Repeated calls for the same {trigger_type, trigger_id, tool_name} return the existing proposal instead of duplicating. Args: trigger_type, proposed_action, tool_name (required); optional trigger_id, diagnosis, tool_args, scope_key, memory_refs. Returns {proposal_id, status, risk_level, policy_result, deduplicated}. restart_host_unit tool_args: `server`, `unit`; it restarts only a unit the host's needrestart OWES, unless you add `reason: \"incident\"` plus the `situation_id` or `alert_id` of an OPEN situation/alert that names that unit on that host (B-2556). An incident restart is NEVER auto-approved, is re-checked at dispatch (a resolved or unrelated link refuses as incident_link_stale), and the database/edge/fusebox/ssh/network units are refused regardless. Poll for the human's decision with `list_action_proposals` — it is how you learn a proposal became approved."

    # --- File an agent finding (B-226/B-227 sanctioned low-risk action) ---
    # The durable counterpart to create_action_proposal: for a significant issue
    # with NO bounded/allow-listed remediation, the agent files a backlog ticket a
    # human picks up. Writes one BacklogItem in family "ops-agent-findings" (status
    # open) — no infra. actor_present resource policy; the inner create runs
    # privileged. See OpsCenter.Domain.AgentFindingFile.
    tool :file_agent_finding, AgentFindingFile, :file,
      description:
        "Surface a significant operational issue that has NO bounded/allow-listed remediation by filing a backlog ticket for a human — the durable counterpart to create_action_proposal (which is for bounded, approvable actions). Files one backlog item in family \"ops-agent-findings\", status open, with the next B-NNN number, attributed to you. Repeated calls for the same {trigger_type, trigger_id} return the existing open finding (deduplicated) instead of spamming the backlog (the ops cron re-runs every 15 min). Args: trigger_type, trigger_id, title, summary, recommended_action (required); optional severity, runbook. Returns {status, number, deduplicated, backlog_status}. Read the filed ticket back with `get_backlog_item`."

    # --- Propose an optimization mission (advisory improvement target) ---
    # The forward-looking sibling of file_agent_finding: instead of surfacing
    # something already wrong, it proposes a MEASURABLE platform improvement
    # target grounded in data. Writes one BacklogItem in family
    # "optimization-missions" (status open) — no infra. actor_present resource
    # policy; the inner create runs privileged. See
    # OpsCenter.Domain.OptimizationMissionFile.
    tool :propose_optimization_mission, OptimizationMissionFile, :file,
      description:
        "File an ADVISORY optimization mission: a suggested platform optimization target grounded in measured data, for a human to pick up. Unlike file_agent_finding (which surfaces something already wrong), this proposes a measurable improvement — the dimension to move (cost/latency/reliability/utilization/waste), the metric, the current baseline, a proposed target, and how the improvement would be VERIFIED. Files one backlog item in family \"optimization-missions\", status open, with a server-assigned next B-NNN number, attributed to you. Repeated calls for the same {trigger_type, trigger_id} return the existing open mission (deduplicated) instead of spamming the backlog. Args: trigger_type, trigger_id, title, objective, dimension, metric, baseline, target, expected_benefit, how_to_measure (required); optional evidence, confidence, impact, complexity. Returns {status, number, deduplicated, backlog_status}. Read the filed ticket back with `get_backlog_item`."
  end

  # Mobile read API (B-158): resourceful reads (real identity) go through
  # AshJsonApi, served under /api/v1 by OpsCenterWeb.Api.V1.JsonApiRouter with
  # an OpenAPI spec at /api/v1/open_api (for TS client type generation). The
  # composite projections (drift, mission-control) are plain controllers — they
  # are computed views, not resources.
  json_api do
    routes do
      base_route "/alerts", Alert do
        index :active
        get(:read)
      end

      base_route "/incidents", Incident do
        index :read
        get(:read)
      end
    end
  end

  resources do
    resource Server
    resource Project
    resource Vm
    resource Database
    resource Deployment
    resource OpsCenter.Domain.Release
    resource ReleaseChannel
    resource OpsCenter.Domain.ReleaseCandidate
    resource HealthCheck
    resource Metric
    resource HostFact
    resource OpsCenter.Domain.ManagedService
    resource ProjectNodeStatus
    resource OpsCenter.Domain.BuildJob
    resource MaintenanceWindow
    resource OpsCenter.Domain.Secret
    resource OpsCenter.Domain.ContainerBinding
    resource OpsCenter.Domain.ProjectMembership
    resource OpsCenter.Domain.Backup
    resource Alert
    resource OpsCenter.Domain.AlertNotification
    resource OpsCenter.Domain.AlertAffectedProject
    resource AlertClaim
    resource OpsCenter.Domain.NotificationPreference
    resource OpsCenter.Domain.AlertSuppression
    resource OpsCenter.Domain.SloMeasurement
    resource MaintenanceWindow
    resource Incident
    resource OpsCenter.Domain.Conversation
    resource OpsCenter.Domain.Message

    # Declarative reconciliation control plane (see docs/future-architecture.md)
    resource OpsCenter.Domain.ProjectIntent
    resource OpsCenter.Domain.Placement
    resource OpsCenter.Domain.ReplicaState
    # B-160: phone devices registered for Expo push beside the Discord hooks
    resource OpsCenter.Domain.PushDevice
    # B-3014: paired Garmin watches + their short-lived pairing attempts
    resource OpsCenter.Domain.WatchDevice
    resource OpsCenter.Domain.WatchPairing
    # B-670 (epic B-668): append-only cgroup usage time-series for cost allocation
    resource OpsCenter.Domain.ReplicaUsageSample
    resource OpsCenter.Domain.SwapAttempt
    # B-445 §A: per-sub-step timings for start_vm_for_version — the 85-90% of
    # a swap that was a single opaque span until now.
    resource OpsCenter.Domain.VmStartStep
    # B-2321: build + gate step timings, the history deadlines derive from.
    resource OpsCenter.Domain.StepTiming
    resource OpsCenter.Domain.BuildArtifact
    resource OpsCenter.Domain.IndexArtifact
    resource IndexReplicaState
    resource OpsCenter.Domain.ReconcilerDecision
    resource OpsCenter.Domain.ConvergerDivergence
    resource OpsCenter.Domain.BuildQueue
    resource OpsCenter.Domain.VmBootToken
    # B-1452 (SEC-01): subject-bound capability grants replacing the shared
    # INTERNAL_API_TOKEN bearer (dual-read; revocation is operator-gated).
    resource OpsCenter.Domain.CapabilityGrant
    resource OpsCenter.Domain.ServerNetworkPool
    resource OpsCenter.Domain.OperatorAction
    resource MaintenancePlan
    resource RebootWave
    resource OpsCenter.Domain.PublicEndpointStatus
    resource OpsCenter.Domain.Cron
    resource OpsCenter.Domain.CronRun
    resource OpsCenter.Domain.BackgroundProcess
    resource OpsCenter.Domain.BackgroundProcessState
    resource CronControl
    resource ProcessControl
    resource OpsCenter.Domain.CertificateStatus
    resource OpsCenter.Domain.MonitoringDispatchState
    resource LogFinding
    resource Signal
    resource Situation
    resource SituationDisposition
    resource SituationNotification
    resource OpsCenter.Insight.ChangeEvent
    resource OpsCenter.Domain.DependencySnapshot
    resource OpsCenter.Domain.DepPackageCache
    resource OpsCenter.Domain.DepPackageAdvisory
    resource AdvisoryWaiver
    # B-5059: the add-on registry.
    resource OpsCenter.Domain.Addon
    resource AlertDeferral
    resource OpsCenter.Domain.ProjectGitState
    resource AgentActionProposal
    resource McpToolCall

    # Gated infra-mutation MCP primitive (B-544; no data layer; delegates to
    # OpsCenter.Agent.Executor.dispatch_approved after a server-side approval +
    # allow-list re-validation). The agent's only path to a mutation.
    resource ActionDispatch

    # Create-side proposal-authoring MCP primitive (B-545; no data layer;
    # actor_present; delegates to OpsCenter.Agent.Proposals.author after a
    # deterministic server-side classification). The agent authors proposals; the
    # control plane records + gates them. Mirror of ActionDispatch.
    resource ActionProposalCreate

    # File-an-agent-finding MCP primitive (B-226/B-227 sanctioned low-risk action;
    # no data layer; actor_present; delegates to the BacklogItem create action).
    # The durable counterpart to ActionProposalCreate: surfaces an unbounded issue
    # as a backlog candidate for a human, instead of a bounded approvable action.
    resource AgentFindingFile

    # Propose-an-optimization-mission MCP primitive (no data layer; actor_present;
    # delegates to the BacklogItem create action). The forward-looking sibling of
    # AgentFindingFile: files an advisory, measurable improvement target (family
    # "optimization-missions") instead of surfacing an existing problem.
    resource OptimizationMissionFile

    # Record-an-incident-review MCP primitive (2026-12-10; no data layer;
    # actor_present; delegates to OpsCenter.Incidents for the publish/shadow/
    # dismiss write and to BacklogItem for follow-ups). The write side of the
    # series queue; the deterministic contract is the gate, not admin.
    resource IncidentReview

    # Live-state MCP observability (B-320; no data layer; reads replica_states /
    # project_intents / build_queue / VictoriaLogs instead of the dead
    # deployments + consul vms tables)
    resource FleetStatus

    # Read-only tenant-DB query surface (B-528; no data layer; admin-gated;
    # delegates to OpsCenter.Infrastructure.ProjectQuery / the <slug>_ro role)
    resource ProjectQuery

    # Append-only audit of read-only project-DB queries (B-529)
    resource OpsCenter.Domain.QueryAudit

    # Operator control-plane write surface (B-340; no data layer; admin-gated;
    # repin / pause / resume / reevaluate / recycle_vm — defers to the reconciler)
    resource FleetControl

    # B-1610: read-only rule → remediation-owner map (no data layer)
    resource RemediationCoverage

    # Project memory MCP surface (no data layer; delegates to OpsCenter.Agent.Memory)
    resource MemoryEntry

    # Fleet-wide durable staging buffer for the memory "sleep" pipeline
    resource OpsCenter.Agent.MemoryStaging

    # Per-user-per-machine incremental-harvest cursors
    resource OpsCenter.Agent.MemoryCheckpoint

    # B-2828 (H9-P3): short-lived ops-agent host-SSH cert minting (no data
    # layer; delegates to OpsCenter.ControlPlane.SshCertSigner)
    resource SshCertEntry

    # B-3260: campaign flight tracking — the campaign itself plus its
    # append-only audit trail and durable observation envelope.
    resource OpsCenter.Domain.Campaign
    resource OpsCenter.Domain.CampaignActivity
    resource OpsCenter.Domain.CampaignEvent
  end
end

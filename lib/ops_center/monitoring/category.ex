defmodule OpsCenter.Monitoring.Category do
  @moduledoc """
  The coarse grouping on top of `alert_type`: **what kind of work fixes it**.

  Two consumers read it. A human filters their feed by it ("show me
  availability, not dependency noise"), and an agent takes a whole
  `{project, category}` as one unit of work ("all `:dependencies` alerts for
  other_app → one upgrade PR"). Both want the same axis, which is why
  it is the work, not the subsystem: `dep_vulnerable` is `:dependencies`, not
  `:security`, because an upgrade PR fixes it. Severity says how urgent it is.

  The table lives here, in one place, rather than as a callback in every rule
  file: it also covers alert types no rule emits (historical rows, legacy
  health checks), the migration backfill uses the same source, and the whole
  taxonomy can be reviewed at a glance. A rule may still override it with
  `c:OpsCenter.Monitoring.Rule.category/0`.

  `CategoryCoverageTest` fails if any `Alert.alert_type` value is missing.
  """

  @categories [
    :availability,
    :deploy,
    :capacity,
    :database,
    :dependencies,
    :host_updates,
    :security,
    :application,
    :platform
  ]

  @by_alert_type %{
    # --- availability: users cannot reach the app, or it is not doing its job
    service_down: :availability,
    service_recovered: :availability,
    all_replicas_down: :availability,
    app_down_vm_present: :availability,
    app_health_critical: :availability,
    app_heartbeat_stale: :availability,
    app_not_serving: :availability,
    app_degraded: :availability,
    health_signal_stale: :availability,
    ha_proxy_down: :availability,
    ha_proxy_stale: :availability,
    haproxy_backend_stale: :availability,
    object_store_degraded: :availability,
    # B-21: project crons. Failing/overrunning jobs are the app's own code;
    # missed/no-replica slots are availability.
    cron_failed: :application,
    cron_missed: :availability,
    cron_overrun: :application,
    cron_no_replica: :availability,
    cron_checkin_late: :availability,
    # B-46: a worker that is down is availability; one that crash-loops is the app's code.
    background_process_down: :availability,
    background_process_flapping: :application,

    # --- deploy: getting the desired version/config onto running VMs
    stuck_deployment: :deploy,
    convergence_stuck: :deploy,
    swap_drain_stalled: :deploy,
    stale_version_vm: :deploy,
    recreate_suppressed: :deploy,
    apply_migrate_failed: :deploy,
    build_step_failures: :deploy,
    build_agent_down: :deploy,
    pg_writer_degraded: :deploy,
    boot_token_stuck: :deploy,
    env_build_failing: :deploy,
    schema_migrations_lagging: :deploy,
    sidecar_mount_mismatch: :deploy,

    # --- capacity: something is full or about to be
    high_cpu: :capacity,
    high_memory: :capacity,
    high_disk: :capacity,
    disk_high: :capacity,
    host_storage_pressure: :capacity,
    host_swap_high: :capacity,
    pool_reservation_pressure: :capacity,
    vm_disk_pressure: :capacity,
    vm_memory_pressure: :capacity,
    vm_oom_killed: :capacity,

    # --- database: Postgres, Patroni, PgBouncer, backups
    replication_lag: :database,
    patroni_leader_absent: :database,
    patroni_member_unhealthy: :database,
    mysql_group_degraded: :database,
    mysql_tables_not_group_ready: :database,
    redis_replication_degraded: :database,
    db_connection_pressure: :database,
    db_disk_pressure: :database,
    pg_bouncer_queueing: :database,
    pg_bouncer_client_slots: :database,
    pg_bouncer_pool_wedged: :database,
    migration_lock_stuck: :database,
    idle_transaction_wedge: :database,
    backup_stale: :database,
    backup_archive_stale: :database,

    # --- Meilisearch build/ship/serve: fleet plumbing, so `platform`
    # (decided 2026-10-27 — not a category of its own).
    meilisearch_sync_lag: :platform,
    meilisearch_memory_high: :platform,
    meilisearch_task_backlog: :platform,
    meilisearch_indexing_stalled: :platform,
    meili_serving_stale: :platform,
    meili_activation_lag: :platform,
    meili_ship_failing: :platform,
    meili_ship_lag: :platform,
    meili_transport_failing: :platform,
    meili_recv_quota_set: :platform,
    meili_warm_cold: :platform,

    # --- dependencies: an upgrade PR in the project's repo fixes it
    dep_outdated: :dependencies,
    dep_vulnerable: :dependencies,
    major_version_available: :dependencies,

    # --- host_updates: packages, pins and images on the fleet itself
    host_vulnerable: :host_updates,
    host_updates_pending: :host_updates,
    reboot_wave_aborted: :host_updates,
    guest_image_stale: :host_updates,
    vendor_artifact_stale: :host_updates,
    falco_stale: :host_updates,

    # --- security: something happened that should not have
    host_critical_event: :security,
    host_unexpected_process: :security,
    host_security_warning: :security,
    host_unexpected_outbound: :security,
    host_new_listener: :security,
    host_file_integrity_drift: :security,
    host_config_drift: :security,
    ssh_brute_force: :security,
    falco_silent: :security,
    # B-2723: the external port scan found a TCP port open on a host's public
    # or floating IP outside that host's allowlist.
    unexpected_public_port: :security,
    # B-2753: the per-host guard found a firecracker VMM running outside the
    # declared sandbox posture (NNP off, capabilities beyond the set, wrong uid,
    # or --no-seccomp).
    vm_sandbox_regression: :security,
    # B-2723: the internal path canary found a should-be-closed guest-isolation
    # path succeeding from a real guest vantage (H1a/H2/H3 regression).
    guest_path_open: :security,
    # B-3077: bound secrets past their rotation age (dashboard report).
    secret_rotation_due: :security,

    # --- application: the app's own logs say it is unhappy
    cron_not_run: :application,
    error_rate_spike: :application,
    repeated_identical_errors: :application,
    connection_failure: :application,
    transport_error_class: :application,

    # --- platform: the control plane, host daemons, and the monitor itself
    host_silent: :platform,
    # B-5119: a log-analysis rule, but its subject is the host's guest resolver
    nxdomain_spike: :platform,
    zpool_degraded: :platform,
    sidecar_volume_corrupt: :platform,
    control_plane_unit_failed: :platform,
    converger_action_failing: :platform,
    managed_service_down: :platform,
    undeclared_vm: :platform,
    undeclared_unit: :platform,
    duplicate_observed_ip: :platform,
    reconciler_silent: :platform,
    reconciler_divergence: :platform,
    loop_vs_shadow_divergence: :platform,
    fusebox_peer_unreachable: :platform,
    fusebox_host_health: :platform,
    fusebox_rpc_failures: :platform,
    fusebox_restart_storm: :platform,
    haproxy_rogue_instance: :platform,
    artifact_gc_stalled: :platform,
    victoria_logs_down: :platform,
    logs_unreadable: :platform,
    log_shipping_silent: :platform,
    app_probe_stale: :platform,
    cloudflare_ranges_refresh: :platform,
    github_token_rejected: :platform,
    rule_evaluate_timeout: :platform,
    monitoring_dispatch_stale: :platform,
    # Certificates are renewed by the edge, not by the project (decided 2026-10-27).
    tls_certificate_expiring: :platform
  }

  @doc "Every category, in display order."
  @spec all() :: [atom()]
  def all, do: @categories

  @doc "The static `alert_type => category` table."
  @spec table() :: %{atom() => atom()}
  def table, do: @by_alert_type

  @doc """
  The category for an alert type. An unmapped type falls back to `:platform`
  (admin-facing) rather than failing the upsert — the coverage test is what
  keeps the table complete, not a crash in the alert path.
  """
  @spec for_alert_type(atom()) :: atom()
  def for_alert_type(alert_type), do: Map.get(@by_alert_type, alert_type, :platform)

  @doc "A rule's category: its own override if it declares one, else the table."
  @spec for_rule(module(), atom()) :: atom()
  def for_rule(rule_module, alert_type) do
    case rule_override(rule_module) do
      c when c in @categories -> c
      _ -> for_alert_type(alert_type)
    end
  end

  defp rule_override(rule_module) do
    if Code.ensure_loaded?(rule_module) and function_exported?(rule_module, :category, 0),
      do: rule_module.category()
  rescue
    _ -> nil
  end
end

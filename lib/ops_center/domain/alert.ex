defmodule OpsCenter.Domain.Alert do
  @moduledoc """
  A monitoring finding, one row per `{service_name, alert_type}`.

  ## Status belongs to the operator (B-1538)

  `status` is written by two parties that must not fight: the rule engine, which
  upserts a finding on every evaluation, and an operator, who acknowledges. Until
  B-1538 `:status` sat in `upsert_fields` while `Monitoring.dispatch/1` passed a
  hardcoded `status: :active`, so an acknowledgement survived exactly until the
  next tick — seconds, in practice. The only surviving effect was `acked?/1`
  suppressing the Discord notify; the row never left the board.

  `Server.status` had already answered this one resource away: it is excluded
  from `upsert_fields` because "once the row exists, status belongs to the
  operator. A reporter must never be able to undo a drain." The same invariant
  holds here, with one complication a Server does not have — an alert legitimately
  needs `:resolved -> :active` on re-fire. So `status` stays in `upsert_fields`
  and the TRANSITION is computed instead, from the existing row, by
  `Monitoring.next_status/1`. An acknowledgement is preserved while it is live and
  lapses back to `:active` on its own once `acknowledged_until` passes.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshJsonApi.Resource],
    authorizers: [Ash.Policy.Authorizer]

  import OpsCenter.Domain.Alert.ScopeArguments

  alias OpsCenter.Domain.Alert.Validations.AckWindow
  alias OpsCenter.Domain.AlertAffectedProject
  alias OpsCenter.Domain.Project

  postgres do
    table "alerts"
    repo OpsCenter.Repo

    # The query both consumers run: "open alerts for this project in this
    # category" (a member's feed, an agent's work batch).
    custom_indexes do
      index [:project_id, :category, :status]
      index [:category, :status]
    end
  end

  # An ack shorter than this is transient silence ("I am looking at it now") and
  # needs no justification. Anything longer is a triage VERDICT, and a verdict
  # with no reason is how the same finding gets re-triaged from scratch after it
  # lapses. It is also the ceiling the agent executor enforces on itself, so the
  # two bounds are the same number by construction rather than by coincidence.
  @reason_required_after_minutes 30

  # A mute always expires, and this ceiling is deliberately the one the fleet
  # already chose. `AlertSuppression` runs a ladder of 4 h for a non-admin, 24 h
  # for an admin, and 7 days only via a mix task with written justification
  # (`SuppressionDurationCap`, proposal §9.2). An acknowledgement is the same
  # decision reached from the other end — per-alert rather than per-rule — so it
  # gets the same ceiling, with the written justification moved IN-BAND as a
  # required `ack_reason` instead of living in a shell history somewhere.
  #
  # Longer horizons for standing accepted risk (a vulnerability blocked by
  # upstream bounds, a deliberate version pin) are a policy change, not a
  # constant: they belong in the open question on B-1538, not in a bigger number
  # here.
  @max_ack_days 7

  @doc "Minutes of acknowledgement allowed before a reason becomes mandatory."
  def reason_required_after_minutes, do: @reason_required_after_minutes

  @doc "The furthest into the future any acknowledgement may reach."
  def max_ack_days, do: @max_ack_days

  # Mobile read API (B-158): routes are declared on the domain (§ json_api).
  json_api do
    type "alert"
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :active
    define :recent
    define :create
    define :update
    define :upsert_for_service
    define :resolve
    define :open
    define :acknowledged
    define :acknowledge, args: [:acknowledged_until]
    define :extend_ack, args: [:acknowledged_until]
    define :clear_ack
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :service_name,
        :alert_type,
        :severity,
        :status,
        :message,
        :consecutive_failures,
        :first_failed_at,
        :metadata,
        :project_id,
        :category
      ]
    end

    create :upsert_for_service do
      accept [
        :service_name,
        :alert_type,
        :severity,
        :status,
        :message,
        :consecutive_failures,
        :first_failed_at,
        :original_first_failed_at,
        :notified_at,
        :resolved_at,
        :metadata,
        :project_id,
        :category
      ]

      upsert? true
      upsert_identity :active_service_alert

      upsert_fields [
        :severity,
        :message,
        :consecutive_failures,
        :metadata,
        :status,
        :first_failed_at,
        :original_first_failed_at,
        :notified_at,
        :resolved_at,
        :project_id,
        :category
      ]
    end

    update :update do
      require_atomic? false

      accept [
        :severity,
        :status,
        :message,
        :consecutive_failures,
        :notified_at,
        :resolved_at,
        :metadata
      ]
    end

    update :resolve do
      require_atomic? false

      accept []

      change set_attribute(:status, :resolved)
      change set_attribute(:resolved_at, &DateTime.utc_now/0)
    end

    update :acknowledge do
      description """
      Mute a triaged alert until a deadline, recording WHY.

      This is not `resolve`: the condition is still true and the rule is still
      right. It is the verdict "seen, accepted, ask me again later" — which the
      board had no way to express, so a finding triaged four times looked exactly
      like one nobody had opened (B-1538).
      """

      require_atomic? false

      argument :acknowledged_until, :utc_datetime, allow_nil?: false

      argument :ack_reason, :string,
        allow_nil?: true,
        description:
          "Why this is accepted, and the ticket that decided it. Required past #{@reason_required_after_minutes} minutes."

      accept []

      validate {AckWindow, []}

      change set_attribute(:status, :acknowledged)
      change set_attribute(:acknowledged_at, &DateTime.utc_now/0)
      change set_attribute(:acknowledged_until, arg(:acknowledged_until))
      change set_attribute(:ack_reason, arg(:ack_reason))
    end

    update :extend_ack do
      require_atomic? false

      argument :acknowledged_until, :utc_datetime, allow_nil?: false

      argument :ack_reason, :string, allow_nil?: true

      accept []

      validate {AckWindow, []}

      change set_attribute(:acknowledged_until, arg(:acknowledged_until))

      # An extension with no fresh reason keeps the one already recorded, rather
      # than blanking it — the reason is the durable half of an acknowledgement.
      change fn changeset, _ctx ->
        case Ash.Changeset.get_argument(changeset, :ack_reason) do
          nil -> changeset
          reason -> Ash.Changeset.force_change_attribute(changeset, :ack_reason, reason)
        end
      end
    end

    update :clear_ack do
      description "Drop an acknowledgement early and put the alert back on the board."

      require_atomic? false

      accept []

      change set_attribute(:status, :active)
      change set_attribute(:acknowledged_at, nil)
      change set_attribute(:acknowledged_until, nil)
      change set_attribute(:ack_reason, nil)
    end

    read :active do
      scope_arguments()
      prepare build(sort: [first_failed_at: :desc])
      filter expr(status == :active)
    end

    read :open do
      description """
      Every alert the monitoring loop still OWNS: active plus acknowledged.

      B-1538: `dispatch/1` used to load only `:active`, so an acknowledged row was
      invisible to it — which broke the acknowledgement twice over. The upsert
      lookup missed it and re-opened it as `:active` on the next tick, and the
      resolution sweep could never clear it once the underlying condition went
      away, leaving a muted row that nothing would ever retire.
      """

      prepare build(sort: [first_failed_at: :desc])
      filter expr(status in [:active, :acknowledged])

      scope_arguments()
    end

    read :acknowledged do
      description """
      Alerts currently muted by an operator, with the reason and the expiry.

      A mute that cannot be listed is indistinguishable from a rule that was
      quietly deleted, so this read is the counterweight to `:active` dropping
      acknowledged rows.
      """

      prepare build(sort: [acknowledged_until: :asc])
      filter expr(status == :acknowledged)

      scope_arguments()
    end

    read :recent do
      argument :limit, :integer, default: 100

      scope_arguments()

      prepare build(sort: [inserted_at: :desc], limit: arg(:limit))
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
      # A mission_user sees the alerts of every project it belongs to — the ones
      # the project owns AND the ones it is affected by (a host it runs on, a
      # database it shares). The owner is always among the affected links, so
      # one check covers both. Platform alerts with no affected project stay
      # with the full-access roles above.
      authorize_if expr(exists(affected_projects.memberships, user_id == ^actor(:id)))
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :service_name, :string do
      allow_nil? false
      public? true
    end

    attribute :alert_type, :atom do
      # B-073: this list MUST contain every alert_type the system can emit.
      # `OpsCenter.Monitoring.alert_type/1` derives the type from a rule
      # module's short name (`Module.split |> List.last |> Macro.underscore`),
      # so each `lib/ops_center/monitoring/rules/<name>.ex` produces
      # `:<name>`. A missing entry makes `Alert.upsert_for_service` fail with
      # `InvalidAttribute` — the alert is silently dropped and the failure
      # spams the log every tick. The whole host-security (B-034) surface was
      # being dropped this way. Canonical spelling for every rule-derived
      # type is the `Macro.underscore` of its module name, so a multi-cap
      # module like `HAProxyStale`/`PgWriterDegraded` produces
      # `:ha_proxy_stale`/`:pg_writer_degraded` (NOT `:haproxy_stale` /
      # `:pgwriter_degraded` — those were dead enum entries no rule ever
      # emitted, removed under B-073).
      # `test/ops_center/monitoring/alert_type_coverage_test.exs` guards this
      # against drift — keep it green when adding/renaming a rule.
      constraints one_of: [
                    # General service / infra
                    :service_down,
                    :service_recovered,
                    :high_cpu,
                    :high_memory,
                    :high_disk,
                    :disk_high,
                    # B-434: per-host meili-dataset / pool / ZFS-snapshot pressure
                    # from the host_facts feed (what aggregate disk_high can't see).
                    :host_storage_pressure,
                    # B-1063: a host has stopped reporting on BOTH host-daemon
                    # channels (host_facts + the fusebox heartbeat) — the "this
                    # box is a zombie" page. a compute host was wedged for 3.5h on
                    # 2026-09-03 with nothing owning the question, because its
                    # guest VMs kept heart-beating from inside the dead host.
                    :host_silent,
                    # B-1063: installed-but-not-activated updates on a host —
                    # the scheduled-bounce signal that would have caught the
                    # 83-day-old kernel before it faulted.
                    :host_updates_pending,
                    # B-3046: the most recent real reboot wave aborted.
                    :reboot_wave_aborted,
                    # B-1071: a running VM is serving an image baked long ago. The guest
                    # userspace is frozen at the last deploy; no host-level update signal
                    # describes it, and nothing refreshes it in place.
                    :guest_image_stale,
                    # B-1071: a newer MAJOR is available for a control app. Never taken
                    # automatically; this exists so the choice is made, not forgotten.
                    :major_version_available,
                    # B-852: a zpool is not ONLINE (health was collected since
                    # B-434 and read by nothing until now).
                    :zpool_degraded,
                    # B-872: an ext4 sidecar zvol has recorded errors. Silent by
                    # nature — a corrupt scratch makes rsync abort mid-directory,
                    # which reads as a successful partial sync.
                    :sidecar_volume_corrupt,
                    # B-1544: a declared sidecar mounted at a malformed path, or never
                    # mounted — the guest is writing to its rootfs instead.
                    :sidecar_mount_mismatch,
                    # B-877: a drain_when_idle swap is holding the OUTGOING VM
                    # waiting for drain_safe. Invisible otherwise — deployment_status
                    # says converged as soon as the new VM heartbeats.
                    :swap_drain_stalled,
                    # B-698: host systemd unit failed/stopped (haproxy, fusebox,
                    # pgbouncer, patroni...) — the host-service blind spot.
                    :control_plane_unit_failed,
                    # B-821: a database has no recent SUCCESSFUL dump. Per-database,
                    # so a partial run names what it dropped — the nightly job
                    # reported success for two weeks while omitting example_app and
                    # ops_center entirely.
                    :backup_stale,
                    # B-840: the OFFSITE end — no recent Tarsnap archive. Fails
                    # independently of backup_stale, which is why both exist.
                    :backup_archive_stale,
                    # B-823: a declared ManagedService is not live on a host.
                    :managed_service_down,
                    # B-826: running, but declared by nothing (the mirror case)
                    :undeclared_vm,
                    # B-1060: declared, but running the WRONG version — a VM at a
                    # hash that is neither desired nor part of a recent swap.
                    # UndeclaredVm cannot see it (the VM does belong to a project)
                    # and OrphanVmReaper cannot either (two VMs of one placement
                    # share a replica row, and the survivor's heartbeat wins).
                    :stale_version_vm,
                    # B-836: the unit half — a systemd service running that no
                    # ManagedService declares.
                    :undeclared_unit,
                    # B-828: a certificate we serve is near expiry / unreadable
                    :tls_certificate_expiring,
                    # B-2524: a project's object-storage bucket fails authenticated reads
                    :object_store_degraded,
                    # B-21: project crons run by the control plane
                    :cron_failed,
                    :cron_missed,
                    :cron_overrun,
                    :cron_no_replica,
                    :cron_checkin_late,
                    # B-46: declared background processes
                    :background_process_down,
                    :background_process_flapping,
                    # B-540: agent-room sprawl / ephemeral-MUC leak. The rule was
                    # registered without its alert_type, so every finding it made
                    # was silently DROPPED (caught by AlertTypeCoverageTest).
                    :replication_lag,
                    :stuck_deployment,
                    :patroni_leader_absent,
                    # B-358: a Patroni follower absent / non-streaming (HA degraded).
                    :patroni_member_unhealthy,
                    # B-31: MySQL group / Redis replication (automatic failover).
                    :mysql_group_degraded,
                    # B-45: tables the MySQL group refuses writes to.
                    :mysql_tables_not_group_ready,
                    :redis_replication_degraded,
                    # B-2525: an authoritative converger whose action keeps failing.
                    :converger_action_failing,
                    # Reconciler / swap
                    :all_replicas_down,
                    :app_down_vm_present,
                    :convergence_stuck,
                    :duplicate_observed_ip,
                    :reconciler_silent,
                    :reconciler_divergence,
                    # B-978: the app-dead self-heal is being refused on a host —
                    # its control-plane edge has no healthy backend (so absent
                    # heartbeats are :unknown, not :dead) or the per-host
                    # recreate breaker opened. Correct refusals, unresolved host
                    # fault: without this alert the fix would trade a
                    # VM-stopping storm for an invisible outage.
                    :recreate_suppressed,
                    # B-8: an in-place restart failed in migrate/restart (app down)
                    :apply_migrate_failed,
                    :loop_vs_shadow_divergence,
                    # Fusebox / cluster
                    :fusebox_peer_unreachable,
                    :fusebox_host_health,
                    :fusebox_rpc_failures,
                    # HAProxy — spellings match `Macro.underscore` of the rule
                    # module names: HAProxyDown → :ha_proxy_down,
                    # HAProxyStale → :ha_proxy_stale.
                    :ha_proxy_down,
                    :ha_proxy_stale,
                    # B-080: edge 5xx while the app is healthy (stale backend IP)
                    :haproxy_backend_stale,
                    # B-070: rogue HAProxy instance shadowing the systemd unit
                    :haproxy_rogue_instance,
                    # B-101: fusebox self-deploy restart storm (control-plane flap)
                    :fusebox_restart_storm,
                    # Database — PgWriterDegraded → :pg_writer_degraded
                    :db_connection_pressure,
                    :db_disk_pressure,
                    :pg_bouncer_queueing,
                    :pg_writer_degraded,
                    # 2026-06-25 outage: a stuck/contended LOCK TABLE
                    # schema_migrations on the leader (MigrationLockStuck).
                    :migration_lock_stuck,
                    # B-849: any long-open transaction on the leader with sessions
                    # queued behind it (the generalisation of the above).
                    :idle_transaction_wedge,
                    # VM capacity
                    :vm_disk_pressure,
                    :vm_memory_pressure,
                    # B-591: host swap high AND host RAM also exhausted. Without
                    # this the HostSwapHigh alert is silently dropped when it
                    # leaves shadow (2026-07-22). B-1044 removed its `:climbing`
                    # arm — occupancy of a zram device is not pressure.
                    :host_swap_high,
                    # B-1044: a process was ACTUALLY OOM-killed in a VM's cgroup.
                    # The memory event worth paging for, as opposed to the swap
                    # occupancy that kept being mistaken for one.
                    :vm_oom_killed,
                    # B-1004: pooler client slots near max_client_conn — the wall
                    # that 503'd app.example.com, invisible to the pool-level rules.
                    :pg_bouncer_client_slots,
                    # B-2252: a host's pooler holds 0 leader connections for a DB
                    # its VMs use while peers hold theirs (a compute host, 22 h unseen).
                    :pg_bouncer_pool_wedged,
                    # B-103: serving replica with un-run DB migrations
                    :schema_migrations_lagging,
                    # B-247: in-VM /health :critical on a kernel-running VM
                    # (crash-loop blind spot) + the monitor-the-monitor staleness guard.
                    # :app_health_critical is retired (B-337 consolidation) but kept
                    # here so historical alert rows still read; no rule emits it now.
                    :app_health_critical,
                    :health_signal_stale,
                    # B-337/B-299: the single app-dead alert (kernel-up but in-VM
                    # heartbeat stale), all roles — supersedes :app_health_critical.
                    :app_heartbeat_stale,
                    # B-608 (B-607 Pillar 1): a kernel-up, beating node that
                    # self-reports it can't make progress (app_status=degraded —
                    # DB pool exhausted / Oban producer stalled). Observe-only
                    # (reconciler acts at B-610); shadow until 2026-08-01.
                    :app_degraded,
                    # B-112: ArtifactGc not deleting (stuck :gc_eligible)
                    :artifact_gc_stalled,
                    # B-114: VictoriaLogs not listening on a host (log gap)
                    :victoria_logs_down,
                    # B-5113: logs collected but unreadable (select password).
                    :logs_unreadable,
                    # B-1740
                    :log_shipping_silent,
                    # Build pipeline
                    :build_step_failures,
                    :build_agent_down,
                    # Secrets bootstrap
                    :boot_token_stuck,
                    # B-1613: EnvBuilder raises for a project → stale env on deploy
                    :env_build_failing,
                    # Dependencies
                    :dep_outdated,
                    :dep_vulnerable,
                    # B-1434: Ubuntu USN against a package on a bare-metal host.
                    :host_vulnerable,
                    # B-1444: the host's Falco detection ruleset or engine is
                    # behind upstream. A pinned security tool that nothing
                    # re-examines is a frozen one.
                    :falco_stale,
                    # B-1483: an artifact installed by URL (firecracker,
                    # meilisearch, victorialogs, tarsnap, the asdf toolchain) is
                    # behind upstream or carries a published advisory. dpkg, apk
                    # and Hex see none of these — the Ansible pin was the whole
                    # inventory, written once and compared to nothing.
                    :vendor_artifact_stale,
                    # B-2203: HAProxy's Cloudflare edge list was updated from
                    # Cloudflare's published ranges, or a refresh was refused or
                    # failed. Event-sourced (13 h TTL), raised by the job.
                    :cloudflare_ranges_refresh,
                    # B-41: GitHub refused the stored GitHub token; the release
                    # channel fell back to anonymous. Event-sourced (1 h TTL).
                    :github_token_rejected,
                    # B-2213: a Meili host rejoined the search pool with its
                    # prewarm capped or failed. Event-sourced (6 h TTL).
                    :meili_warm_cold,
                    # Host security (B-034 S1–S8)
                    :host_critical_event,
                    :host_unexpected_process,
                    # 2026-06-29: notify-tier catch-all for unmapped WARNING host
                    # security events (was defaulting to page via HostCriticalEvent).
                    :host_security_warning,
                    :host_unexpected_outbound,
                    :host_new_listener,
                    :host_file_integrity_drift,
                    :host_config_drift,
                    :ssh_brute_force,
                    :falco_silent,
                    # B-2723 (H11): the external port scan found a TCP port open
                    # on a fleet host's public/floating IP outside the host's
                    # allowlist. Event-sourced (25 h TTL, 6 h scan cadence),
                    # raised by the scanner job, page tier.
                    :unexpected_public_port,
                    # B-2753: the per-host guard found a firecracker VMM outside
                    # the declared sandbox posture. Event-sourced (2 h TTL, 2 min
                    # guard cadence), raised by the guard job, page tier.
                    :vm_sandbox_regression,
                    # B-2723 (H11): the internal path canary found a should-be-
                    # closed guest-isolation path succeeding from a real guest
                    # vantage. Event-sourced (1 h TTL, 5 min cadence), raised by
                    # the canary job, page tier.
                    :guest_path_open,
                    # B-3077: bound secrets older than 180 days (dashboard report).
                    :secret_rotation_due,
                    # B-447 (monitor-the-monitor): a rule's evaluate/0 blew its
                    # budget and was killed — that rule's alerts are blind.
                    :rule_evaluate_timeout,
                    # B-447: the dispatch path itself went silent (deadman via
                    # DispatchWatchdog) — ALL alerting is blind.
                    :monitoring_dispatch_stale,
                    # Infrastructure services
                    :meilisearch_sync_lag,
                    # B-093 (folded into B-094): host Meilisearch RSS over budget
                    :meilisearch_memory_high,
                    # B-113 follow-up: Meilisearch indexing task queue over budget
                    :meilisearch_task_backlog,
                    # B-783: indexing STOPPED, as distinct from a merely deep
                    # queue — the two are indistinguishable by depth alone.
                    :meilisearch_indexing_stalled,
                    # B-454: serving Meili corpus stale vs the builder (ship starved)
                    :meili_serving_stale,
                    # B-833: snapshot RECEIVED but not promoted — the
                    # received→adopted gap, minutes scale (distinct from the
                    # 8h/24h corpus-age signal above)
                    :meili_activation_lag,
                    # B-453: a per-host `zfs send` in the build→serve transport is failing
                    :meili_ship_failing,
                    # B-1646: a quota on a Meili recv base — the drift that
                    # wedged a compute host's replication for 9 h (2026-09-29)
                    :meili_recv_quota_set,
                    # B-1550: the host-side app prober stopped producing
                    # readings while the host heartbeats (a frozen probe clock)
                    :app_probe_stale,
                    # B-87: an HTTP app that does not answer the host probe
                    # while its VM is up and its heartbeat is fresh or absent
                    :app_not_serving,
                    # B-860: how far a serving host's RECEIVED hwm trails the
                    # builder's newest cut — the ship half as an outcome rather
                    # than an error, so it also covers a send that is never
                    # attempted. Fills the gap the three signals above left
                    # between them on 2026-07-31.
                    :meili_ship_lag,
                    # B-3510: the transport cycle failing before any send
                    # (quiesce/snapshot/crash) — invisible to ship_lag and
                    # ship_failing, which both need a send or a cut to exist.
                    :meili_transport_failing,
                    # B-220: ZFS pool reservation exhaustion (host-ENOSPC precursor)
                    :pool_reservation_pressure,
                    # B-1967: log-analysis rules (`LogAnalysis.Registry`). The
                    # scanner escalates their findings through the same
                    # `Monitoring` upsert, so each rule's short name must be
                    # here too, or every escalated finding is rejected.
                    :cron_not_run,
                    :error_rate_spike,
                    :repeated_identical_errors,
                    :connection_failure,
                    # B-2491
                    :transport_error_class,
                    # B-5119: host-scoped DNS failure concentration
                    :nxdomain_spike
                  ]

      allow_nil? false
      public? true
    end

    attribute :severity, :atom do
      constraints one_of: [:info, :warning, :critical]
      default :warning
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:active, :resolved, :acknowledged]
      default :active
      public? true
    end

    attribute :message, :string do
      public? true
    end

    attribute :consecutive_failures, :integer do
      default 0
      public? true
    end

    attribute :first_failed_at, :utc_datetime do
      public? true
    end

    # B-3234: the age of a problem is the single most useful triage fact, and
    # `first_failed_at` is rewritten by every re-open (and was clobbered
    # fleet-wide by a one-shot migration on 2026-11-25). Keep the FIRST start
    # in its own column so no writer can lose it. `Monitoring.upsert_finding`
    # and the scorer both prefer this value.
    attribute :original_first_failed_at, :utc_datetime do
      public? true
    end

    attribute :resolved_at, :utc_datetime do
      public? true
    end

    attribute :notified_at, :utc_datetime do
      public? true
    end

    attribute :acknowledged_at, :utc_datetime do
      public? true
    end

    attribute :acknowledged_until, :utc_datetime do
      public? true
    end

    # B-1538: an acknowledgement with no reason re-creates the same problem one
    # expiry later, because the next reader cannot tell it was ever triaged.
    # Deliberately NOT in `upsert_fields` — like `status`, it is operator intent,
    # and a reporter must never overwrite it.
    attribute :ack_reason, :string do
      public? true
    end

    attribute :metadata, :map do
      default %{}
      public? true
    end

    # What kind of work fixes this alert (`OpsCenter.Monitoring.Category`). The
    # filter humans and agents slice the board by, together with `project_id`.
    attribute :category, :atom do
      constraints one_of: OpsCenter.Monitoring.Category.all()
      allow_nil? false
      default :platform
      public? true
    end

    timestamps()
  end

  relationships do
    # The OWNER: the one project whose thing is broken; nil for a host or
    # platform alert. Written by `Monitoring.Attribution` on every upsert.
    belongs_to :project, Project do
      public? true
    end

    has_many :notifications, OpsCenter.Domain.AlertNotification

    # Everyone who should SEE it: the owner, projects sharing the broken thing,
    # and — for an unowned host alert — every project on that host.
    has_many :affected_project_links, AlertAffectedProject do
      public? true
    end

    many_to_many :affected_projects, Project do
      through AlertAffectedProject
      source_attribute_on_join_resource :alert_id
      destination_attribute_on_join_resource :project_id
      public? true
    end
  end

  identities do
    identity :active_service_alert, [:service_name, :alert_type]
  end
end

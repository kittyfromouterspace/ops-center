defmodule OpsCenter.Monitoring.Registry do
  @moduledoc """
  Single source of truth for the set of monitoring rules.

  Currently a hardcoded module list — Tier 2 may make this dynamic
  (e.g. config-driven). Keeping it static for now keeps the runbook
  enforcement simple: at boot, walk this list and assert every
  module's runbook exists.

  ## Boot-time enforcement

  `validate!/0` is called from `OpsCenter.Application.start/2`. In
  `:dev` and `:test` it raises on a missing runbook (devs see the
  problem immediately). In `:prod` it logs `:critical` and continues
  (manifest §1.6 — visibility before action — a missing runbook is
  drift, not a fail-stop reason; we don't take prod down because docs
  are out of sync).
  """

  alias OpsCenter.Monitoring.Rule
  alias OpsCenter.Monitoring.Rules.AllReplicasDown
  alias OpsCenter.Monitoring.Rules.ArtifactGcStalled
  alias OpsCenter.Monitoring.Rules.BootTokenStuck
  alias OpsCenter.Monitoring.Rules.BuildAgentDown
  alias OpsCenter.Monitoring.Rules.BuildStepFailures
  alias OpsCenter.Monitoring.Rules.ConvergenceStuck
  alias OpsCenter.Monitoring.Rules.DbConnectionPressure
  alias OpsCenter.Monitoring.Rules.DbDiskPressure
  alias OpsCenter.Monitoring.Rules.DuplicateObservedIp
  alias OpsCenter.Monitoring.Rules.HAProxyStale
  alias OpsCenter.Monitoring.Rules.LogShippingSilent
  alias OpsCenter.Monitoring.Rules.LogsUnreadable
  alias OpsCenter.Monitoring.Rules.PgBouncerQueueing
  alias OpsCenter.Monitoring.Rules.PgWriterDegraded
  alias OpsCenter.Monitoring.Rules.VictoriaLogsDown
  alias OpsCenter.Monitoring.Rules.VmDiskPressure
  alias OpsCenter.Monitoring.Rules.VmMemoryPressure
  alias OpsCenter.Monitoring.Runbooks

  require Logger

  @rules [
    AllReplicasDown,
    # B-112: ArtifactGc not deleting — artifacts stuck :gc_eligible past
    # 2x grace. The canary for the silent GC failure that ran for weeks
    # (2026-06-07 disk saturation). Cross-cutting; ships in shadow.
    ArtifactGcStalled,
    # B-114: VictoriaLogs liveness — RPC each host, check :9428 is
    # listening. The log-pipeline watcher (FalcoSilent lesson). Shadow.
    VictoriaLogsDown,
    # B-1740: a log source that shipped all day went quiet (the watcher's watcher).
    LogShippingSilent,
    LogsUnreadable,
    BuildStepFailures,
    # B-082: build pipeline liveness — fusebox-cluster membership +
    # build_queue claim recency. Cross-project; ships in shadow.
    BuildAgentDown,
    # B-069 follow-up: a VM whose first secret bootstrap has been failing
    # too long (unconsumed boot token). Cross-project; ships in shadow.
    BootTokenStuck,
    # B-1613: a project's env cannot be built → deploys silently keep the old
    # env file (ops_center ran 17 days on a frozen env, 2026-09-10..27).
    OpsCenter.Monitoring.Rules.EnvBuildFailing,
    ConvergenceStuck,
    # 2026-06-25: a migrate wedging the schema_migrations lock (the exampleapp
    # outage — one idle-in-transaction holder → 136 blocked migrates → every
    # fresh web boot hung in migrate → 503). Instance-wide pg_stat_activity scan
    # on the leader; catches a stuck lock in ANY project DB.
    OpsCenter.Monitoring.Rules.MigrationLockStuck,
    # B-849: the general case of the same physics — ANY long-open transaction on
    # the leader serialising sessions behind it (one stalled create_backlog_item
    # queued 22 sessions for 28 min, seen only because someone looked by hand).
    # Instance-wide pg_stat_activity scan. Notify.
    OpsCenter.Monitoring.Rules.IdleTransactionWedge,
    OpsCenter.Monitoring.Rules.DiskHigh,
    # B-434: per-host meili-dataset / pool / ZFS-snapshot pressure from the
    # host_facts feed — the failure classes aggregate DiskHigh can't see
    # (meili 98% while the pool shows 82%; the 215 GB snapshot leak). Notify.
    OpsCenter.Monitoring.Rules.HostStoragePressure,
    # B-852: a zpool that is not ONLINE. `pools[].health` has been collected
    # since B-434 and read by NOTHING — every storage rule keys on percentages —
    # so a DEGRADED or FAULTED pool was silent on hosts where every byte we own
    # lives on ZFS. Severity is decided by the pool's redundancy, because a fault
    # on a mirror is a resilver and a fault on a single-disk pool is data loss.
    OpsCenter.Monitoring.Rules.SidecarVolumeCorrupt,
    OpsCenter.Monitoring.Rules.SidecarMountMismatch,
    OpsCenter.Monitoring.Rules.SwapDrainStalled,
    OpsCenter.Monitoring.Rules.ZpoolDegraded,
    # B-698: a HOST systemd unit is failed or stopped (a build host's haproxy sat
    # `failed` for a week, cutting every VM on the host off the control-plane
    # :443 hairpin, with nothing alerting). Reads the host_facts `services`
    # section. Notify; shadow until 2026-07-30.
    OpsCenter.Monitoring.Rules.ControlPlaneUnitFailed,
    # B-821: a database has no recent SUCCESSFUL dump. Per-database, so a
    # partial run names the databases it dropped — the nightly job reported
    # overall success for two weeks while silently omitting example_app and
    # ops_center. Notify; shadow until 2026-08-07 (every row is stale on first
    # deploy because `last_backup_at` had never been written).
    OpsCenter.Monitoring.Rules.BackupStale,
    # B-840: the OFFSITE half of the same nightly job — is there a recent Tarsnap
    # archive? B-821 asks "did the dump succeed"; an upload that fails after a
    # successful dump leaves that green with nothing recoverable. The two go
    # blind for different reasons, so neither can mask the other. Reads a cached
    # host fact (the ~7s tarsnap listing runs hourly on the host, never in
    # evaluate/0). Notify; shadow until 2026-08-07 while the fact lands.
    OpsCenter.Monitoring.Rules.BackupArchiveStale,
    # B-823: ONE generic rule for every declared non-Project thing (ManagedService)
    # — replaces the pattern of writing a bespoke rule per service after each
    # outage. Notify; shadow until 2026-08-14 while the registry is seeded.
    OpsCenter.Monitoring.Rules.ManagedServiceDown,
    # B-826: the mirror of the rule above — RUNNING but declared by nothing.
    # ManagedServiceDown only ever finds problems with things someone already
    # thought to write down; this is what finds the next chat-vm. :info tier,
    # steady state clean (residue was zero on the live fleet once B-825 declared
    # chat-vm). Shadow until 2026-08-14.
    OpsCenter.Monitoring.Rules.UndeclaredVm,
    # B-836: the UNIT half of the same default-deny. ControlPlaneUnitFailed
    # structurally cannot answer it — since B-824 its watch-list comes FROM the
    # declarations, so its residue is always empty. Reads the full running-service
    # inventory fusebox now reports. Notify; shadow until 2026-08-14.
    OpsCenter.Monitoring.Rules.UndeclaredUnit,
    # B-828: TLS expiry on the domains we serve. Zero of the previous 57 rules
    # covered certificates — certbot renews and chat-cert-sync distributes,
    # and nothing verified either. Reads CertificateStatus (no I/O on the tick).
    # Notify; shadow until 2026-08-14.
    OpsCenter.Monitoring.Rules.TlsCertificateExpiring,
    # B-2524: a project bucket failing authenticated reads (the 2026-11-05 region-a
    # 504s nothing saw). Reads the rows Jobs.ObjectStoreProbe writes each minute;
    # no I/O on the tick. Notify; shadow until 2026-11-14.
    OpsCenter.Monitoring.Rules.ObjectStoreDegraded,
    # B-21: project crons (read CronRun rows + the scheduler cursor). Notify;
    # shadow until 2027-01-07 while the first projects adopt crons.
    OpsCenter.Monitoring.Rules.CronFailed,
    OpsCenter.Monitoring.Rules.CronMissed,
    OpsCenter.Monitoring.Rules.CronOverrun,
    OpsCenter.Monitoring.Rules.CronNoReplica,
    # B-42: check-in crons (the app runs the job) that did not report success.
    OpsCenter.Monitoring.Rules.CronCheckinLate,
    # B-46: declared background processes (read BackgroundProcessState rows the
    # sync writes each minute). Notify; shadow until 2027-01-14.
    OpsCenter.Monitoring.Rules.BackgroundProcessDown,
    OpsCenter.Monitoring.Rules.BackgroundProcessFlapping,
    # B-591: host swap occupancy high. B-1044 REMOVED its `:climbing` arm, which
    # fired on deploy churn and called it "active memory pressure" — now only
    # swap ≥90% AND host RAM ≥90% (what parked zram cannot explain). Notify.
    OpsCenter.Monitoring.Rules.HostSwapHigh,
    # B-1004: a pooler approaching max_client_conn. DbConnectionPressure and
    # PgBouncerQueueing watch POOL saturation (cl_waiting) — a different failure;
    # every pool can be idle while the host is at the client-slot wall. a build host
    # sat at 964/1000 invisibly. Reads host_facts (no pooler connection: at the
    # ceiling you cannot open one). Notify; shadow until 2026-08-17.
    OpsCenter.Monitoring.Rules.PgBouncerClientSlots,
    # B-2252: a host's pooler holds 0 leader connections for a DB its VMs use
    # while peers hold theirs (a compute host example_app, 22 h unseen 2026-10-24). Reads
    # the leader's pg_stat_activity per source host; needs pg_read_all_stats and
    # says so when blind. Notify; Convergers.PgBouncerPool owns the fix.
    OpsCenter.Monitoring.Rules.PgBouncerPoolWedged,
    # B-1044: a process was ACTUALLY OOM-killed in a VM's cgroup — the memory
    # signal worth waking someone for, and the one the fleet could not report.
    # Alerts on the DELTA of cgroup_oom_kill (cumulative, resets on VM restart),
    # not its value. Pages; shadow until 2026-08-13 to prove reset handling.
    OpsCenter.Monitoring.Rules.VmOomKilled,
    OpsCenter.Monitoring.Rules.FuseboxHostHealth,
    OpsCenter.Monitoring.Rules.FuseboxPeerUnreachable,
    OpsCenter.Monitoring.Rules.FuseboxRpcFailures,
    # B-1063: the fleet had NO working "a host went away" page. The three rules
    # that should have covered it were each structurally unable to fire, and
    # a compute host sat wedged for 3.5h on 2026-09-03 while Discord took 124 messages
    # an hour about flapping meili/falco units. This rule owns the one question
    # none of them did: has this host stopped talking on every channel?
    OpsCenter.Monitoring.Rules.HostSilent,
    # B-1063: the PREVENTIVE half of HostSilent. `unattended-upgrades` installs
    # and nothing reboots, so the fleet accumulates un-activated kernels
    # indefinitely — a compute host was 83 days and 8 releases behind when it died of a
    # kernel bug the installed kernel had moved past, and every other host was
    # behind too. Notify: nothing is broken when it fires, a bounce just needs
    # scheduling.
    OpsCenter.Monitoring.Rules.HostUpdatesPending,
    # B-3046: the most recent real reboot wave aborted (its reason, its host).
    OpsCenter.Monitoring.Rules.RebootWaveAborted,
    OpsCenter.Monitoring.Rules.GuestImageStale,
    OpsCenter.Monitoring.Rules.MajorVersionAvailable,
    OpsCenter.Monitoring.Rules.HAProxyDown,
    HAProxyStale,
    # B-080: app healthy but the edge returns 5xx — HAProxy routing to a
    # stale/reaped backend IP. Cross-project; ships in shadow.
    OpsCenter.Monitoring.Rules.HaproxyBackendStale,
    # B-070: rogue HAProxy instance outside systemd (2026-06-03 class).
    OpsCenter.Monitoring.Rules.HaproxyRogueInstance,
    # B-101: fusebox self-deploy restart storm (2026-06-06 class). Per-host
    # journal start count via Fusebox RPC; ships in shadow, quiet on :unknown.
    OpsCenter.Monitoring.Rules.FuseboxRestartStorm,
    OpsCenter.Monitoring.Rules.PatroniLeaderAbsent,
    # B-358: a Patroni FOLLOWER gone absent / non-streaming (leader-absent rules
    # miss it). Catches the silent HA hole that left a compute host out for hours.
    # Ships in shadow.
    OpsCenter.Monitoring.Rules.PatroniMemberUnhealthy,
    # B-31: the MySQL group and Redis replication behind automatic failover.
    OpsCenter.Monitoring.Rules.MysqlGroupDegraded,
    OpsCenter.Monitoring.Rules.MysqlTablesNotGroupReady,
    OpsCenter.Monitoring.Rules.RedisReplicationDegraded,
    # B-2525: an authoritative converger whose action keeps failing (PatroniMember
    # failed every attempt from 2026-07 on a missing sudo grant, silently).
    # Ships in shadow.
    OpsCenter.Monitoring.Rules.ConvergerActionFailing,
    # B-1060: a VM running at a hash that is neither desired nor part of a recent
    # swap — the leak OrphanVmReaper cannot see, because two VMs of one placement
    # collapse into one replica_states row and the survivor's heartbeat wins.
    # Reads kernel truth (RunningVms), not the replica table. Notify; shadow
    # until 2026-09-10.
    OpsCenter.Monitoring.Rules.StaleVersionVm,
    OpsCenter.Monitoring.Rules.HostCriticalEvent,
    OpsCenter.Monitoring.Rules.HostUnexpectedProcess,
    OpsCenter.Monitoring.Rules.HostUnexpectedOutbound,
    OpsCenter.Monitoring.Rules.HostFileIntegrityDrift,
    OpsCenter.Monitoring.Rules.HostConfigDrift,
    OpsCenter.Monitoring.Rules.SshBruteForce,
    OpsCenter.Monitoring.Rules.HostNewListener,
    OpsCenter.Monitoring.Rules.FalcoSilent,
    # B-454: serving Meili corpus stale vs the builder (transport/activation
    # starved) — reads IndexReplicaState. Notify; shadow until 2026-07-10.
    OpsCenter.Monitoring.Rules.MeiliServingStale,
    # B-833: bytes LANDED but activation is not promoting them — the
    # received→adopted gap the activation controller already gates on and nothing
    # alerted on (44 min observed against a 10 min threshold). Complements
    # MeiliServingStale, which measures corpus AGE at an 8h/24h scale and stays
    # silent in this window. Reads IndexReplicaState; no RPCs.
    # Notify; shadow until 2026-08-13.
    OpsCenter.Monitoring.Rules.MeiliActivationLag,
    # B-453: a per-host `zfs send` in the build→serve transport is failing (the
    # silent per-host divergence that froze a compute host for 4 days) — reads the build
    # box's last transport-cycle result. Notify; shadow until 2026-07-18.
    OpsCenter.Monitoring.Rules.MeiliShipFailing,
    # B-860: the SHIP half as an outcome — how far a serving host's received hwm
    # trails the builder's newest cut, whatever the cause. The three rules above
    # each missed the 2026-07-31 freeze from a different side: activation lag was
    # exactly ZERO (the host had adopted all it received), MeiliServingStale wants
    # 8h and the incident ran 5.3, and MeiliShipFailing needs a cycle to be
    # actively reporting an error so it resolved mid-outage. Warns at the
    # transport's own force-ship budget. Reads host_facts (~60s); no RPCs, so it
    # still speaks when the transport is the broken thing.
    # Notify; shadow until 2026-08-14.
    OpsCenter.Monitoring.Rules.MeiliShipLag,
    # B-3510: the transport cycle failing as a WHOLE on the build box (quiesce,
    # snapshot, crash), before any send. Every rule above was blind to it for
    # 46 h in December 2026: no send ran, no snapshot was cut. One status RPC.
    # Notify with a 30 min grace.
    OpsCenter.Monitoring.Rules.MeiliTransportFailing,
    PgWriterDegraded,
    # B-053: VM capacity pressure — ship in :shadow, promote after 1 week
    VmDiskPressure,
    VmMemoryPressure,
    # B-054: DB host capacity — ship in :shadow
    DbConnectionPressure,
    PgBouncerQueueing,
    DbDiskPressure,
    # B-079: two replicas reporting the same observed_ip on one server
    # (the 2026-06-03 build-pipeline IP-collision class). Cross-project.
    DuplicateObservedIp,
    # B-058: dependency freshness / vulnerability monitoring
    OpsCenter.Monitoring.Rules.DepVulnerable,
    OpsCenter.Monitoring.Rules.HostVulnerable,
    OpsCenter.Monitoring.Rules.DepOutdated,
    # B-1444: Falco's own currency — the detector is a dependency too.
    OpsCenter.Monitoring.Rules.FalcoStale,
    # B-1483: the layer between the package managers — firecracker, meilisearch,
    # victorialogs, tarsnap and the asdf toolchain arrive by URL, so dpkg/apk/Hex
    # see none of them and the Ansible pin was the entire inventory.
    OpsCenter.Monitoring.Rules.VendorArtifactStale,
    # B-093 (folded into B-094): Meilisearch host RSS over budget — both
    # nodes index + serve since the Phase 2 active/active cutover.
    OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh,
    # B-113 follow-up: Meilisearch task queue backlog before LMDB fsync
    # pressure saturates the host.
    OpsCenter.Monitoring.Rules.MeilisearchTaskBacklog,
    # B-783: queue DEPTH cannot distinguish "busy" from "stopped" — this one
    # measures whether work is finishing.
    OpsCenter.Monitoring.Rules.MeilisearchIndexingStalled,
    # B-220 (B-204 residual): ZFS pool reservation exhaustion — the host-ENOSPC
    # precursor DiskHigh can't see (refreservation eats `available` while zpool
    # FREE looks fine). Consumes the fusebox pool_pressure signal. Cross-project;
    # notify, shadow until 2026-06-29.
    OpsCenter.Monitoring.Rules.PoolReservationPressure,
    # B-1646: a quota on a Meili recv base — the drift that wedged a compute host's
    # replication for 9 h (2026-09-29). Fires as soon as any quota appears.
    OpsCenter.Monitoring.Rules.MeiliRecvQuotaSet,
    # B-103: serving replica with un-run DB migrations (the 2026-06-06
    # cafemanager class). Cross-project; shadow until 2026-06-14.
    OpsCenter.Monitoring.Rules.SchemaMigrationsLagging,
    # B-337/B-299: the single app-dead alert — a kernel-up VM whose app stopped
    # heartbeating (pump health=ok masks it), for EVERY role. Keys on the
    # universal in-VM ReplicaState.app_last_heartbeat_at, so it covers the
    # non-HTTP singletons the old HTTP-only AppHealthCritical (B-247, retired)
    # could not, and fires on the same condition the reconciler now self-heals
    # (B-337). Notify (audit trail for the auto-recreate); shadow until 2026-06-30.
    OpsCenter.Monitoring.Rules.AppHeartbeatStale,
    # B-1550: the app prober itself went quiet (frozen app_probe_at, fresh pump).
    OpsCenter.Monitoring.Rules.AppProbeStale,
    # B-87: an HTTP app that does not answer the host probe while its VM is up
    # and its in-VM heartbeat is fresh or was never sent (runtimes that send the
    # heartbeat from their own loop, sites that send none). Notify after 180 s.
    OpsCenter.Monitoring.Rules.AppNotServing,
    # B-608 (Pillar 1 of B-607): a node that is BEATING but self-reports it cannot
    # make progress — the "mode B" wedge (DB pool exhausted / Oban producer
    # stalled) a wall-clock heartbeat can't see. Reads the in-VM ReplicaState
    # app_status verdict. OBSERVE-ONLY (reconciler acts only at B-610); ships in
    # shadow until 2026-08-01 to validate the signal before anything consumes it.
    OpsCenter.Monitoring.Rules.AppDegraded,
    # B-247 (monitor-the-monitor): the in-VM /health signal itself went stale — a
    # frozen HealthChecker (the 2026-05-27 B-147 class) feeding /drift + SLI
    # burn-rate. Notify; shadow until 2026-06-25.
    OpsCenter.Monitoring.Rules.HealthSignalStale,
    # B-447 (monitor-the-monitor): a rule's evaluate/0 blew its time budget and
    # was killed — that rule's alerts are blind. Findings are engine-injected by
    # `Monitoring.evaluate_rules/2` (evaluate/0 here returns []); registered so
    # the full-dispatch resolve path clears it when the rule recovers.
    OpsCenter.Monitoring.Rules.RuleEvaluateTimeout,
    # B-978: the `recreate_app_dead` self-heal is being REFUSED on a host —
    # either its control-plane edge has no healthy backend (so no app there can
    # register a heartbeat, and "app dead" is really "I cannot hear you") or the
    # per-host recreate circuit breaker has opened. Both refusals are correct;
    # neither is a fix, and while one holds, app-dead recovery is off for that
    # host. Without this rule B-978 would trade a VM-stopping storm for an
    # invisible outage. Page; shadow until 2026-08-21.
    OpsCenter.Monitoring.Rules.RecreateSuppressed,
    # B-8: an in-place restart failed in migrate/restart, so the app is down.
    OpsCenter.Monitoring.Rules.ApplyMigrateFailed,
    # B-3077: bound secrets older than 180 days, one finding per project.
    # Dashboard only: the standing report that keeps rotation routine.
    OpsCenter.Monitoring.Rules.SecretRotationDue
  ]

  # B-023: rules scoped to a single project (evaluated by ProjectMonitor).
  @per_project_rules [
    AllReplicasDown,
    BuildStepFailures,
    ConvergenceStuck,
    HAProxyStale
  ]

  # B-023: platform / host-level rules (evaluated by MonitoringTick).
  @cross_project_rules @rules -- @per_project_rules

  @spec rules() :: [module()]
  def rules, do: @rules

  @doc """
  Rules whose findings are submitted by a job rather than by their own
  `evaluate/0`. Their alerts must be excluded from absence-based resolution —
  see `OpsCenter.Monitoring.Rule.job_fired?/0`.
  """
  def job_fired_rules do
    Enum.filter(@rules, fn mod ->
      function_exported?(mod, :job_fired?, 0) and mod.job_fired?()
    end)
  end

  @doc "Per-project rules evaluated reactively by ProjectMonitor (B-023)."
  @spec per_project_rules() :: [module()]
  def per_project_rules, do: @per_project_rules

  @doc "Cross-project / platform rules evaluated by MonitoringTick (B-023)."
  @spec cross_project_rules() :: [module()]
  def cross_project_rules, do: @cross_project_rules

  @doc """
  Validate every registered rule's runbook exists. Behaviour split by
  `Mix.env/0` — see module doc.
  """
  @spec validate!() :: :ok
  def validate! do
    runbook_dir = Runbooks.dir()

    missing =
      @rules
      |> Enum.reject(&runbook_exists?(&1, runbook_dir))
      |> Enum.map(fn mod -> {mod, runbook_path_safe(mod)} end)

    case missing do
      [] ->
        Logger.debug("Monitoring.Registry: all #{length(@rules)} rules have runbooks")
        :ok

      missing ->
        report_missing(missing)
    end
  end

  # B-2214: a release carries no runbook directory; Runbooks.exists?/2 falls
  # back to the set DocumentSync bakes in at compile time.
  defp runbook_exists?(rule_module, runbook_dir) do
    rule_module |> runbook_path_safe() |> Runbooks.exists?(runbook_dir)
  end

  defp runbook_path_safe(rule_module) do
    if Code.ensure_loaded?(rule_module) and function_exported?(rule_module, :runbook_path, 0) do
      rule_module.runbook_path()
    end
  rescue
    _ -> nil
  end

  defp report_missing(missing) do
    msg =
      "Monitoring.Registry: missing runbooks for " <>
        inspect(Enum.map(missing, fn {mod, path} -> {short(mod), path} end))

    if dev_or_test?() do
      raise msg
    else
      Logger.critical(msg)
      :ok
    end
  end

  defp dev_or_test? do
    env = Application.get_env(:ops_center, :env, Mix.env())
    env in [:dev, :test]
  rescue
    _ -> false
  end

  defp short(mod), do: mod |> Module.split() |> List.last()

  # Compile-time guard: every registered module must implement Rule.
  # Bridges to a regular runtime check so accidental misuse fails loud.
  for mod <- @rules do
    behaviours =
      mod
      |> Code.ensure_compiled()
      |> case do
        {:module, _} ->
          :attributes |> mod.module_info() |> Keyword.get_values(:behaviour) |> List.flatten()

        _ ->
          []
      end

    if Rule not in behaviours do
      IO.warn(
        "Monitoring.Registry: #{inspect(mod)} does not implement OpsCenter.Monitoring.Rule",
        Macro.Env.stacktrace(__ENV__)
      )
    end
  end
end

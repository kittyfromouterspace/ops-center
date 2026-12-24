# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :ash,
  allow_forbidden_field_for_relationships_by_default?: true,
  include_embedded_source_by_default?: false,
  show_keysets_for_all_actions?: false,
  default_page_type: :keyset,
  policies: [no_filter_static_forbidden_reads?: false],
  keep_read_action_loads_when_loading?: false,
  default_actions_require_atomic?: true,
  read_action_after_action_hooks_in_order?: true,
  bulk_actions_default_to_errors?: true,
  transaction_rollback_on_error?: true,
  known_types: [AshPostgres.Timestamptz, AshPostgres.TimestamptzUsec],
  # ash 3.33 requires this explicitly. `:mixed` is what Ash documents as
  # preserving the previous behaviour — chosen deliberately so a security
  # bump does not silently re-tighten length validation on live data.
  # Moving to the recommended `:codepoints` is its own decision (B-1417).
  default_string_length_count: :mixed

config :ash_oban, pro?: false

# CORS for the mobile read API (B-158). Permissive by default for local Expo
# development; tightened in prod via MOBILE_CORS_ORIGINS (config/runtime.exs).
# The API is bearer/api-key authenticated, so origin is a defence-in-depth
# layer, not the primary access control.
config :cors_plug, origin: ["*"]

# B-21: per-cron time zones (Oban.Cron.Expression next_at/last_at).
config :elixir, :time_zone_database, Tz.TimeZoneDatabase

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  ops_center: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Both application/json and application/vnd.api+json map to the "json"
# extension; tell mime which is canonical for that extension.
config :mime, :extensions, %{
  "json" => "application/json"
}

# AshJsonApi (B-158): register the JSON:API media type so the `:accepts ["json"]`
# plug accepts `application/vnd.api+json`. Requires `mix deps.compile mime
# --force` after a change.
config :mime, :types, %{
  "application/vnd.api+json" => ["json"]
}

config :ops_center, Oban,
  engine: Oban.Engines.Basic,
  # Oban pub/sub over BEAM distribution (:pg), NOT PG LISTEN/NOTIFY. ops_center's
  # DATABASE_URL points at PgBouncer :6432 (transaction pooling), which silently
  # breaks LISTEN/NOTIFY (a LISTEN needs a session-pinned backend; txn pooling
  # rebinds every transaction). With the Postgres notifier, an idle Oban producer
  # is never re-woken by an insert — the latent failure mode that left a tenant's
  # per-node indexing queue stalled with a full backlog (B-094, 2026-06-06). The
  # PG notifier is independent of the pooler and rides the same distributed-Erlang
  # cluster the Global peer (below) already requires. ops_center already routes its
  # B-022 pg_notify listener around PgBouncer for the same reason.
  notifier: Oban.Notifiers.PG,
  # B-088: elect the Oban leader over distributed Erlang, NOT the DB. The
  # default Oban.Peers.Database maintains leadership by periodically writing
  # to `oban_peers`; when a Patroni failover leaves this connection pinned to
  # a read-only standby, those writes raise and crash the app (incident
  # 2026-06-04). Global never touches the DB for leadership. Forced again in
  # `OpsCenter.Application.oban_opts/1` so AshOban.config can't drop it.
  peer: Oban.Peers.Global,
  # B-21: project crons get their own queue so an hour-long run never holds a
  # :default slot the platform ticks need.
  queues: [default: 10, backups: 1, crons: 5],
  repo: OpsCenter.Repo,
  plugins: [
    # B-154: bound `oban_jobs` growth. ~534k completed rows (377 MB) had
    # accumulated since 2026-04-19 with NO Pruner — the per-minute cron workers
    # (DatabaseMonitor/HealthChecker/MetricsCollector/ReconcilerShadowRun…)
    # dominate. Job history is not load-bearing: the dashboards read
    # Deployment/ReconcilerDecision, not raw oban_jobs (cf. B-107, which bounded
    # the other unbounded audit writer). 7-day window keeps a week for
    # failed-job (`discarded`) forensics; tunable.
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
    # B-154: rescue jobs orphaned in `executing` by a node restart/crash. With
    # no Lifeline these never leave `executing` (4k stuck rows observed) and the
    # Pruner — which only touches terminal states — can't reclaim them. Returns
    # them to `available` after 60 min so a genuine orphan re-runs (the cron
    # workers are idempotent observers).
    {Oban.Plugins.Lifeline, rescue_after: to_timeout(hour: 1)},
    {Oban.Plugins.Cron,
     crontab: [
       {"30 2 * * *", OpsCenter.Jobs.DatabaseBackup},
       # B-170: MetricsCollector (node_exporter → vmagent → VictoriaMetrics poll)
       # retired — host CPU/mem/disk now ride the fusebox bare-metal heartbeat
       # and are persisted as per-server Metric rows by the heartbeat controller.
       {"*/1 * * * *", OpsCenter.Jobs.HealthChecker},
       {"*/1 * * * *", OpsCenter.Jobs.DatabaseMonitor},
       {"*/1 * * * *", OpsCenter.Jobs.MonitoringTick},
       # B-21: project crons — due slots become CronRunner jobs (queue :crons).
       # Leader-inserted like every entry here, so crons move with leadership.
       {"*/1 * * * *", OpsCenter.Jobs.CronTick},
       # B-46: declared background processes -> guest supervisors (leader only)
       {"*/1 * * * *", OpsCenter.BackgroundProcesses.Sync},
       # B-21: CronRun retention, 30 days.
       {"45 4 * * *", OpsCenter.Jobs.CronRunPruner},
       # B-2483: sustained host-metric anomalies (EWMA/MAD vs the 6 h baseline)
       # become `metric_anomaly` signals — see Insight.MetricAnomaly for the
       # 2 h re-assert + daily cap budget. Leader-only.
       {"*/5 * * * *", OpsCenter.Jobs.MetricAnomalyScan},
       # B-2771: a deploy that regresses within the 2h soak window (health
       # transition or error-rate spike) repins to the previous artifact and
       # pages. The safety net behind automated merges. Leader-only.
       {"2,17,32,47 * * * *", OpsCenter.Deploys.RollbackWatch},
       # B-2483: the Drain template miner over the last 15 min of logs — new
       # shapes and rare-template bursts become :log_template signals.
       # Leader-only.
       {"7,22,37,52 * * * *", OpsCenter.Jobs.LogTemplateScan},
       # B-2484: sshd operator access + Ansible runs + auth-failure bursts →
       # :access / :change / :security signals (the benign_change hint's
       # inputs). Leader-only.
       {"3,13,23,33,43,53 * * * *", OpsCenter.Jobs.SecuritySignalScan},
       # B-2746: HAProxy HTTP logs -> edge_scan / edge_5xx_burst signals. Leader-only.
       {"4,14,24,34,44,54 * * * *", OpsCenter.Jobs.EdgeSignalScan},
       # B-3239: HAProxy access log -> per-project traffic rollups (the last two
       # closed 5-min buckets each pass). Leader-only. B-3237: hourly fold +
       # partitions + retention at :07, after the hour's last rollup pass.
       {"1-59/5 * * * *", OpsCenter.Jobs.TrafficRollup},
       # B-3464: daily janitor for awaiting-approval action proposals —
       # policy-approves the ones current rules graduate (retroactively),
       # rejects stale cards older than 7 days. Leader-only.
       {"37 3 * * *", OpsCenter.Jobs.ProposalJanitor},
       # B-4730: ticketing projection reconciliation (failed re-enqueue +
       # stale inbound refresh). No-ops cheaply on :local installs.
       {"*/15 * * * *", OpsCenter.Planning.TicketPollWorker},
       {"7 * * * *", OpsCenter.Jobs.TrafficMaintenance},
       # B-2621 switch: the daily P3/P4 situation digest — one message per UTC
       # day listing the digest lines the authoritative notifier recorded
       # (live rows only; a quiet day sends nothing).
       {"15 6 * * *", OpsCenter.Jobs.SituationDigest},
       # B-828: refresh observed TLS expiry. Deliberately slow — certificates
       # change on renewal (~60 days), so the monitoring tick's cadence would be
       # ~14,000 needless handshakes a day. The RULE reads stored rows.
       {"7 */6 * * *", OpsCenter.Jobs.CertExpiryCheck},
       # B-2203: bring every HAProxy's Cloudflare edge list (B-2176) to what
       # Cloudflare publishes. Ranges change rarely; 6 h bounds how long a new
       # range can strip real users' CF-Connecting-IP.
       {"23 */6 * * *", OpsCenter.Jobs.CloudflareRangesRefresh},
       {"*/1 * * * *", OpsCenter.Jobs.HeartbeatWatchdog},
       {"*/1 * * * *", OpsCenter.Jobs.ReconcilerShadowRun},
       # B-670 (epic B-668): snapshot live replicas' cgroup counters into
       # replica_usage_samples every minute (Oban-leader-only → exactly 1/min per
       # replica cluster-wide) so per-project monthly compute can be attributed.
       {"*/1 * * * *", OpsCenter.Jobs.SampleReplicaUsage},
       {"*/1 * * * *", OpsCenter.Jobs.StaleBuildReaper},
       # B-2321: finished builds' step timings into step_timings (first run backfills 90d)
       {"*/5 * * * *", OpsCenter.Jobs.CollectBuildTimings},
       # B-069: keep unconsumed boot tokens alive on running VMs so a VM
       # whose first bootstrap missed its TTL window can self-heal.
       {"*/1 * * * *", OpsCenter.Jobs.BootTokenRefresher},
       {"0 * * * *", OpsCenter.Jobs.ArtifactGc},
       # Fleet-wide project-memory "sleep": distill staged agent notes into
       # permanent memory hourly (B-244/B-245). No-op when nothing is staged.
       {"15 * * * *", OpsCenter.Jobs.MemorySleep},
       {"30 0 * * *", OpsCenter.Jobs.OrphanedQueueRowDetector},
       # B-463: keep every (project, server) network pool present + sized to its
       # placement count, so a co-located or reuse project never self-derives an
       # unreserved fc-bridge IP. Idempotent; a no-op on a healthy fleet.
       {"25 * * * *", OpsCenter.Jobs.NetworkPoolBackstop},
       {"*/1 * * * *", OpsCenter.Jobs.SuppressionExpiryWarner},
       {"*/5 * * * *", OpsCenter.LogAnalysis.Scanner},
       # B-2480: shadow correlator — open alerts → situations. Its own job so the
       # alerting tick never waits on it (bounded by a 20 s task timeout).
       {"*/1 * * * *", OpsCenter.Insight.CorrelateJob},
       # B-2524: authenticated read-only ListObjectsV2 per project bucket; the
       # ObjectStoreDegraded rule reads the rows. Its own job: a hung bucket costs
       # up to 15 s and the monitoring tick must not wait on it.
       {"*/1 * * * *", OpsCenter.Jobs.ObjectStoreProbe},
       {"0 9 * * 1", OpsCenter.Jobs.WeeklyNoiseReport},
       {"0 4 * * *", OpsCenter.Jobs.PrunePublicEndpointStatus},
       # B-107: audit-table retention — reconciler_decisions 14d, resolved alerts 90d
       {"20 4 * * *", OpsCenter.Jobs.PruneReconcilerDecisions},
       # B-447: metrics retention (30d) — the unpruned 1.24M-row table is what
       # turned DiskHigh's read into the tick-wedging hang
       {"20 3 * * *", OpsCenter.Jobs.MetricsPruner},
       # B-670 (epic B-668): cost-allocation usage series retention (raw 40 days;
       # closed months are stored in project_usage_months before any delete)
       {"35 3 * * *", OpsCenter.Jobs.ReplicaUsageSamplePruner},
       # B-671 (epic B-668): roll up the previous month's usage into per-mission-group
       # cost_allocations rows, 5:00 UTC on the 1st (after the usage series has a full
       # month + the pruner). Idempotent — upserts on (mission_group, period_start).
       {"0 5 1 * *", OpsCenter.Jobs.CostAllocationRollup},
       # B-094: snapshot retention (keep newest 7) + stale .fusebox-tmp sweep
       {"40 4 * * *", OpsCenter.Jobs.IndexSnapshotGc},
       # B-105: bound vm_boot_tokens growth — prune terminal tokens > 7d
       {"50 4 * * *", OpsCenter.Jobs.PruneExpiredBootTokens},
       {"*/10 * * * *", OpsCenter.Jobs.OrphanVmReaper},
       # B-058: dep package advisory checks every 15 min; daily freshness summary
       {"*/15 * * * *", OpsCenter.Jobs.DepPackageChecker},
       {"0 6 * * *", OpsCenter.Jobs.DependencyFreshnessCheck},
       # B-1071: the guest OS layer. Daily — a rootfs only changes on deploy, and
       # one sample per distinct image covers every VM running it.
       {"30 5 * * *", OpsCenter.Jobs.GuestPackageScan},
       # B-1434: the bare-metal host layer, against Canonical's USN OVAL. Runs
       # BEFORE the guest scan so a morning's host and guest pictures come from
       # the same window. Daily is right: Canonical publishes on its own
       # cadence and host packages only change on an apt run.
       {"15 5 * * *", OpsCenter.Jobs.HostPackageScan},
       # Resolve-only: clears host_vulnerable alerts once the fix is installed,
       # instead of waiting ~22 h for the next full scan.
       {"*/15 * * * *", OpsCenter.Jobs.HostVulnerableRecheck},
       # B-1444: is Falco itself current? Daily, alongside the other scanners
       # and before them in the morning window, because a stale DETECTOR
       # devalues everything they report. Reports only — nothing here updates
       # Falco, and falcoctl-artifact-follow stays masked (B-836/B-873).
       {"45 4 * * *", OpsCenter.Jobs.FalcoCurrencyCheck},
       # B-1483: the layer between the package managers — firecracker,
       # meilisearch, victorialogs, couchdb and the asdf toolchain arrive by
       # URL, so dpkg/apk/Hex see none of them. Daily, in the same morning
       # window as the other scanners; upstream release cadence does not need
       # more, and the job is ~20 unauthenticated GitHub calls against a
       # 60/hour budget. Reports only — it never bumps a pin.
       {"50 4 * * *", OpsCenter.Jobs.VendorArtifactCheck},
       # 2026-10-01: close ops-agent findings whose alert / dep advisories
       # have stayed clear for 24h (76 open, a third of them history).
       {"40 * * * *", OpsCenter.Jobs.FindingJanitor},
       # 2026-10-03: rolling kernel reboots, one step per tick (off unless
       # REBOOT_CAMPAIGN_MODE is set — see Maintenance.RebootCampaign).
       {"*/10 * * * *", OpsCenter.Maintenance.RebootCampaign},
       # B-3042: advance the active reboot wave (idle read when none is active).
       {"*/2 * * * *", OpsCenter.Maintenance.RebootWaveWorker},
       # B-4874: signed platform releases (idle read while the channel is off).
       {"1-59/2 * * * *", OpsCenter.ReleaseChannel.Worker},
       # B-5140: projects following `latest`: poll tags, apply approved ones.
       {"*/2 * * * *", OpsCenter.ControlPlane.LatestTagWorker},
       # B-5261: apply go-live / add-test proposals a person approved.
       {"* * * * *", OpsCenter.Environments.GoLiveWorker},
       # B-5264: refresh test from live (approved by a person), anonymised.
       {"* * * * *", OpsCenter.Environments.RefreshWorker},
       # B-1816: the restart_units rung, one unit per tick, offset from the
       # reboot campaign (off unless UNIT_RESTART_CAMPAIGN_MODE=propose).
       {"5-55/10 * * * *", OpsCenter.Maintenance.UnitRestartCampaign},
       {"*/5 * * * *", OpsCenter.Jobs.GitHubHeadPoller},
       # Meilisearch divergence check: every 15 min, compares both nodes'
       # local doc counts (per-node index since B-094 Phase 2) and upserts
       # the per-node IndexReplicaState rows /drift renders.
       {"*/15 * * * *", OpsCenter.Jobs.MeilisearchSyncCheck},
       # B-195: meili primary→replica ZFS replication cadence. Snapshot/send/adopt
       # on a short interval for a small sync window; gated by
       # `config :ops_center, :meili_replication, enabled: …` (ships dark — no-op
       # until the watched cutover). Only adopts when the primary is actually ahead.
       {"*/2 * * * *", OpsCenter.Jobs.MeiliReplicationTick},
       # B-223: refresh compiled operational docs into Recollect document memory.
       {"15 3 * * *", OpsCenter.Agent.Memory.DocumentSyncWorker},
       # B-224: turn trusted incident sections and resolved findings into Tier 2 memories.
       {"25 3 * * *", OpsCenter.Agent.Memory.LearningLoopWorker}
     ]}
  ]

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :ops_center, OpsCenter.Mailer, adapter: Swoosh.Adapters.Local

# Configure the endpoint
config :ops_center, OpsCenterWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: OpsCenterWeb.ErrorHTML, json: OpsCenterWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: OpsCenter.PubSub,
  live_view: [signing_salt: "Iad1HYQS"]

# B-671 (epic B-668): fleet cost-allocation model inputs. These are the operator-
# maintained monthly pool sizes (from your invoices) plus the allocation policy. The rollup worker
# (OpsCenter.Jobs.CostAllocationRollup) splits the compute pool across
# mission_groups by RAM-weighted usage share and persists a `cost_allocations`
# row per (mission_group, month). Baseline numbers per the 2026-07-20 epic.
config :ops_center, :cost_allocation,
  # Display + persistence currency. v1 records the pool in this currency directly
  # (no FX conversion — see epic non-goals).
  currency: "EUR",
  # Pool A: monthly compute cost (hosting + backups), in `currency`. Split by
  # usage share. Set from your own invoices.
  compute_pool: 0,
  # A separately-tracked search storage cost, carved 100% to `meili_group`
  # (nil = none). 0 folds it into the compute pool.
  meili_pool: 0,
  meili_group: nil,
  # mission_groups the operator absorbs (charged 0), e.g. the control plane and
  # incubating projects. Their computed share is recorded in
  # source_snapshot_json for transparency but monthly_cost_cents is 0.
  absorbed_groups: ["ops_center"],
  # A group needs at least this many usage samples in the period before its mean
  # cgroup memory is trusted as the split weight; below it the model falls back to
  # declared RAM (current replica_states memory limits). Guards the cold-start
  # month when B-670 has only just begun collecting.
  min_samples_for_usage_weight: 100

# Default Discord webhook for system-wide notifications (alerts, deploys without project-specific webhook)
config :ops_center, :discord_webhook_url, nil

# B-087 Phase 2: slugs whose HAProxy backend Fusebox authors as sole writer. The
# HAProxyDeriver excludes these (syncable? → false), so there is exactly one
# writer per backend. MUST match fusebox's `:fusebox_authored_backends`. Empty
# default → the deriver authors every tenant backend (Phase 1). A per-slug cutover
# adds the slug in BOTH repos: deploy fusebox first (starts authoring), then
# ops_center (deriver stands down).
config :ops_center, :fusebox_authored_backends, []
config :ops_center, :github_webhook_secret, "dev-webhook-secret"

# Logger handler: VictoriaLogs (direct HTTP, structured JSON). The legacy syslog
# UDP handler was retired (B-312) — it double-shipped every line to VL via the
# host rsyslog hop; the direct handler already ships the canonical fields.
config :ops_center, :logger, [
  {:handler, :victoria_logger, OpsCenter.VictoriaLogs.Logger, %{}}
]

# B-195: meili primary/replica ZFS-replication topology. Disabled until the
# watched cutover (replica datasets created + app MEILISEARCH_REPLICA_MODE
# deployed). primary = the ingest host; each replica recvs into `base_dataset`
# and serves a clone at `live_mountpoint` (its meilisearch.container Volume).
config :ops_center, :meili_replication,
  # `enabled`/`primary_server`/`replicas` are retained for `MeilisearchSyncCheck`
  # observation only (`MeiliReplication.topology/0`); the B-195 replicate cadence
  # they drove was retired in B-281.
  enabled: false,
  primary_server: nil,
  # B-279 build → serve shard transport (ships dark; `transport_once/0`). The build
  # host quiesces + snapshots its shard set; each serving host receives `send -i`
  # into its recv-BASE dataset (live served `data.ms` untouched until B-280). GC is
  # base-aware (`MeiliBaseLifecycle`). Targets empty until the cutover is wired.
  transport_enabled: false,
  # B-454 option 1: a forced (staleness-override) ship takes a crash-consistent
  # LIVE snapshot instead of quiescing a continuously-indexing builder. Knob so it
  # can be reverted without a redeploy; only affects FORCED cycles.
  transport_force_live_snapshot: true,
  # B-307: activation-lag hysteresis (ms). A serving host within this of the target
  # stays in-pool (converged) instead of re-cloning every tick under a fast-
  # advancing target; must stay well above Meili restart+import time.
  # B-1959: 4 h (was 10 min). Each activation is a cold start (empty page cache),
  # and 10 min rolled both hosts on nearly every ~35-min ship. See
  # `MeiliReplication.activation_lag_threshold_ms/0`.
  activation_lag_threshold_ms: 14_400_000,
  # The sole sharded indexer (deployment config; never also a serving target).
  build_server: nil,
  # @meili-<hwm> rollback snapshots kept on the builder (adopted base + prior).
  rollback_budget: 2,
  serving_targets: [],
  # Legacy primary→replica topology entries (observation only), e.g.
  # %{server: "node-2", base_dataset: "hot/meili-repl",
  #   live_dataset: "hot/meili-live", live_mountpoint: "/var/lib/meilisearch-live"}
  # The served clone must be a SIBLING of the recv base, not a child, or
  # `zfs receive` into the base fails "dataset is busy".
  replicas: []

# XMPP approval bridge (consolidation §5). `approver_jids` maps a run owner's bare
config :ops_center,
  ecto_repos: [OpsCenter.Repo],
  generators: [timestamp_type: :utc_datetime],
  ash_domains: [
    OpsCenter.Accounts,
    OpsCenter.Domain,
    OpsCenter.Planning,
    OpsCenter.CostAllocation
  ],
  ash_authentication: [return_error_on_invalid_magic_link_token?: true],
  # B-2561: the FindingJanitor acts (not just logs) — owner flip 2026-11-14,
  # after the prod dry-run: plan/1 would close 156 of 238 open findings (all
  # 14-day age-outs with no activity), keep 82. The stale 213-open count was
  # already verified; rollback = remove this line (default :shadow).
  finding_janitor_mode: :authoritative,
  # B-2621: situation notifications take authority — the owner flip
  # 2026-11-14, after the replay benchmark passed 8/8 (re-run on scorer v5)
  # and the shadow week. The per-alert announce stands down; P1 pages / P2
  # notifies once / P3+P4 daily digest. Rollback = set back to :shadow.
  situation_notifications: :authoritative,
  # B-3025: /api/v1/watch/pair/poll parks a pending poll for this long before
  # re-reading the DB and responding (so an approval on either node is seen).
  watch_pairing_poll_hold_ms: 20_000,
  # B-3025: max simultaneous held polls per client IP. Past this the endpoint
  # answers immediately, as it did before the long-poll change.
  watch_pairing_poll_max_per_ip: 2

# B-4848: params whose names contain any of these are logged as [FILTERED]
# (request params, socket connect params). Phoenix's default is only
# password + token; prod :info logs are shipped to the log store.
config :phoenix,
       :filter_parameters,
       ~w(password token secret api_key apikey code cookie authorization)

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

config :recollect,
  repo: OpsCenter.Repo,
  database_adapter: Recollect.DatabaseAdapter.Postgres,
  task_supervisor: OpsCenter.TaskSupervisor,
  embedding: [
    provider: Recollect.Embedding.OpenRouter,
    dimensions: 1536,
    credentials_fn: &OpsCenter.Agent.Memory.Credentials.embedding/0
  ],
  extraction: [
    provider: Recollect.Extraction.LlmJson,
    llm_fn: &OpsCenter.Agent.LlmService.chat/2
  ]

config :spark,
  formatter: [
    remove_parens?: true,
    "Ash.Resource": [
      section_order: [
        :authentication,
        :token,
        :user_identity,
        :postgres,
        :resource,
        :code_interface,
        :actions,
        :policies,
        :pub_sub,
        :preparations,
        :changes,
        :validations,
        :multitenancy,
        :attributes,
        :relationships,
        :calculations,
        :aggregates,
        :identities
      ]
    ],
    "Ash.Domain": [section_order: [:resources, :policies, :authorization, :domain, :execution]]
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.1.12",
  # Import environment specific config. This must remain at the bottom
  # of this file so it overrides the configuration defined above.
  ops_center: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__)
  ]

import_config "#{config_env()}.exs"

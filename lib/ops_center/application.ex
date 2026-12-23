defmodule OpsCenter.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias OpsCenter.ControlPlane.HAProxyDeriver

  require Logger

  @impl true
  def start(_type, _args) do
    # B-5166: before any handler, so no crash report ships secrets.
    OpsCenter.Redact.install()
    Logger.add_handlers(:ops_center)

    # B-1434: install nameservers before anything makes an outbound request.
    # Erlang reads /etc/resolv.conf once at VM start and caches it; in a
    # Firecracker guest the BEAM can win that race against the init script's
    # network setup and come up with NO nameservers, failing every lookup with
    # :nxdomain for the life of the VM while a shell in the same guest resolves
    # fine. Observed on 2026-09-08: one ops_center node could not reach
    # api.osv.dev while its peer could.
    OpsCenter.DnsBootstrap.configure()

    # B-011: re-emit Postgrex pool checkout events under the
    # [:ops_center, :db, :pool_checkout] namespace so SliWindow can
    # track per-pool checkout latency. The :repo metadata field carries
    # the repo module name (OpsCenter.Repo or OpsCenter.ControlPlaneRepo).
    :telemetry.attach_many(
      "ops_center-db-pool-checkout",
      [
        [:postgrex, :checkout],
        [:postgrex, :checkout_error]
      ],
      &OpsCenter.Application.handle_db_checkout/4,
      :no_state
    )

    # B-2839: name every FAILED Finch connect (scheme://host:port) — the Req
    # retry banners counted by transport_error_class carry no URL, and the
    # swap-window burst dialer could not be pinned without one. Off with
    # `config :ops_center, :finch_connect_failure_logger, false`.
    OpsCenter.Monitoring.FinchConnectLogger.attach()

    # Tier 1 monitoring: enforce that every registered Monitoring.Rule
    # has a runbook on disk. Raises in :dev/:test, logs :critical in
    # :prod (manifest §1.6 — drift, not fail-stop). See
    # `OpsCenter.Monitoring.Registry.validate!/0`.
    OpsCenter.Monitoring.Registry.validate!()
    OpsCenter.LogAnalysis.Registry.validate!()

    # B-023, replaced by B-1466 (OTP-01): the monitor bootstrap is a
    # supervised child placed after Monitoring.Supervisor (see
    # monitor_bootstrap_child/0 below) — the old unsupervised
    # `Task.start(fn -> Process.sleep(500); ... end)` ran before the tree
    # existed, ignored errors, and omitted monitors permanently on a slow
    # migration.

    children =
      [
        {AshAuthentication.Oauth2Server.Supervisor, [otp_app: :ops_center]},
        OpsCenterWeb.Telemetry,
        OpsCenter.Repo
      ] ++
        replica_repo_child() ++
        [OpsCenter.Startup.MigrationRunner] ++
        oauth_clients_child() ++
        [
          OpsCenter.Vault,
          {OpsCenter.RateLimiter, clean_period: to_timeout(minute: 5)},
          {Cluster.Supervisor,
           [
             Application.get_env(:libcluster, :topologies, []),
             [name: OpsCenter.ClusterSupervisor]
           ]},
          oban_child(),
          {Phoenix.PubSub, name: OpsCenter.PubSub},
          # B-3025: per-IP budget for held watch-pairing polls.
          OpsCenter.Watch.PairingPollRegistry,
          {Task.Supervisor, name: OpsCenter.TaskSupervisor},
          OpsCenter.Monitoring.Supervisor,
          OpsCenter.VictoriaLogs.LogShipper,
          OpsCenterWeb.Endpoint,
          # B-3024: must start after PubSub and Endpoint — it subscribes to
          # Broadcaster topics and broadcasts `changed` on the endpoint's
          # PubSub. One per node; fleet surfaces use one shared topic.
          OpsCenterWeb.ApiSocket.SurfaceNotifier,
          {AshAuthentication.Supervisor, [otp_app: :ops_center]}
          # ControlPlaneCleanup MUST start after ControlPlaneRepo: its
          # boot-Task reads via the B-011 control-plane pool
          # (PruneOrphanedIntents -> Server.read), and if the repo isn't up
          # yet the read raises `could not lookup Ecto repo
          # OpsCenter.ControlPlaneRepo` — the rescue then swallows it and
          # `sync_all_intent_hashes/0` (the B-016 desired_config_hash sweep)
          # never runs. That crash was silent on every deploy since B-011;
          # ordering it last fixes the dead sweep. Observed 2026-06-04
          # while validating B-074.
        ] ++
        control_plane_repo_child() ++
        reconciler_loop_child() ++
        haproxy_deriver_child() ++
        peer_health_child() ++
        topology_address_cache_child() ++
        intent_notification_listener_child() ++
        converger_children() ++
        monitor_bootstrap_child() ++
        addon_monitor_child() ++
        [OpsCenter.Startup.ControlPlaneCleanup]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: OpsCenter.Supervisor, max_restarts: 20, max_seconds: 60]
    Supervisor.start_link(children, opts)
  end

  # B-011: control-plane pool only started when the flag is enabled
  # (disabled in test to avoid sandbox ownership across two pools).
  defp control_plane_repo_child do
    if Application.get_env(:ops_center, :control_plane_pool, true) do
      [OpsCenter.ControlPlaneRepo]
    else
      []
    end
  end

  # Static OAuth 2.1 client registration at boot (B-1266 without mix).
  # Gated in test: the sandbox would otherwise seed rows for whatever the
  # parent process env holds; its tests drive `reconcile/0` directly.
  def oauth_clients_child do
    if Application.get_env(:ops_center, :start_oauth_clients, true) do
      [OpsCenter.Startup.OauthClients]
    else
      []
    end
  end

  # The reactive reconciler loop subscribes globally and reacts to every
  # PubSub event. In tests that means it picks up writes from the SQL
  # sandbox after they're rolled back, which makes its DB writes fail
  # spuriously. Tests start their own Loop instance with subscribe?: false
  # so they don't need the global one.
  defp reconciler_loop_child do
    if Application.get_env(:ops_center, :start_reconciler_loop, true) do
      [OpsCenter.ControlPlane.Reconciler.Loop]
    else
      []
    end
  end

  # B-4868: servers-table addresses for the topology + the boot cache file.
  defp topology_address_cache_child do
    if Application.get_env(:ops_center, :start_topology_address_cache, true) do
      [OpsCenter.Topology.AddressCache]
    else
      []
    end
  end

  # B-5059: the add-on registry's manifest/health cache.
  defp addon_monitor_child do
    if Application.get_env(:ops_center, :start_addon_monitor, true) do
      [OpsCenter.Addons.Monitor]
    else
      []
    end
  end

  defp peer_health_child do
    if Application.get_env(:ops_center, :start_peer_health, true) do
      [OpsCenter.ControlPlane.PeerHealth]
    else
      []
    end
  end

  # B-627/B-628: one Converger.Runner per non-VM divergence class (§2.12). Each is
  # self-gated by its own `mode/0` (:disabled skips the tick), so starting the
  # runner is cheap and the off-switch stays a runtime config flip. Suppressed in
  # test (they exercise the pure diagnose logic directly, no live RPC/DB loop).
  defp converger_children do
    if Application.get_env(:ops_center, :start_convergers, true) do
      converger_specs()
    else
      []
    end
  end

  @doc """
  The `Converger.Runner` child specs — one per divergence class.

  Public, and separate from the `:start_convergers` gate above, so a test can assert
  a converger is actually REACHABLE from the supervision tree. B-1011 is the reason:
  `Composition.apply_plan/2` was correct and had a passing test suite for months
  while nothing in production called it, and a unit test of its logic looked
  identical in that world. Asserting the wiring is the only thing that catches it.
  """
  def converger_specs do
    alias OpsCenter.ControlPlane.Converger.Runner

    [
      Supervisor.child_spec(
        {Runner, converger: OpsCenter.ControlPlane.Convergers.HostStorage},
        id: :converger_host_storage
      ),
      Supervisor.child_spec(
        {Runner, converger: OpsCenter.ControlPlane.Convergers.SwapLedger},
        id: :converger_swap_ledger
      ),
      Supervisor.child_spec(
        {Runner, converger: OpsCenter.ControlPlane.Convergers.Vacate},
        id: :converger_vacate
      ),
      Supervisor.child_spec(
        {Runner, converger: OpsCenter.ControlPlane.Convergers.StaleReplicaReaper},
        id: :converger_stale_replica_reaper
      ),
      # B-656: last-resort VM-rootfs disk-pressure recycle, gated on the app's
      # `undurable_bytes == 0` verdict so a fresh-rootfs recycle never loses
      # un-flushed data. Shadow-first (:disk_pressure_converger_mode).
      Supervisor.child_spec(
        {Runner, converger: OpsCenter.ControlPlane.Convergers.DiskPressure},
        id: :converger_disk_pressure
      ),
      # B-768: restart a patroni whose unit is active but which has dropped out
      # of the raft DCS (the 2026-07-28 ENOSPC → dead raft tick → 3 h with no
      # failover-eligible replica). Shadow-first (:patroni_member_converger_mode).
      Supervisor.child_spec(
        {Runner, converger: OpsCenter.ControlPlane.Convergers.PatroniMember},
        id: :converger_patroni_member
      ),
      # B-827: restart a declared :host_unit its host reports as not active —
      # the ACTION half of ManagedServiceDown/ControlPlaneUnitFailed, which
      # could only ever detect (a build host's haproxy sat `failed` for a week).
      # Excludes patroni (PatroniMember owns it) and fusebox (the RPC runs
      # through it). Shadow-first (:managed_unit_converger_mode).
      Supervisor.child_spec(
        {Runner, converger: OpsCenter.ControlPlane.Convergers.ManagedUnit},
        id: :converger_managed_unit
      ),
      # B-2252: restart a host's pgbouncer whose pool holds 0 leader connections
      # for a database its VMs use while peers hold theirs (a compute host's example_app
      # pool, 22 h on 2026-10-24). One host at a time, 5-min confirm, bounded.
      # Shadow-first (:pgbouncer_pool_converger_mode).
      Supervisor.child_spec(
        {Runner, converger: OpsCenter.ControlPlane.Convergers.PgBouncerPool},
        id: :converger_pgbouncer_pool
      ),
      # B-1011/B-696: reap Placement rows the composition no longer declares.
      # `Composition.apply_plan/2` could always remove them and was never called
      # from production, so every role migration leaked rows into CLUSTER_NODES.
      # Removals only — create/update stay unwired pending B-696's
      # direction-of-authority call. Shadow-first (:placement_orphan_converger_mode).
      Supervisor.child_spec(
        {Runner, converger: OpsCenter.ControlPlane.Convergers.PlacementOrphan},
        id: :converger_placement_orphan
      )
    ]
  end

  # HAProxy deriver — continuously re-syncs HAProxy backend lists from
  # ProjectIntent + ReplicaState (it's the self-healing path that keeps
  # backends pointing at the current `observed_ip` after every swap).
  # Gated solely by `:haproxy_deriver_mode` (:disabled / :shadow /
  # :authoritative), read per-tick at runtime; prod sets it to
  # :authoritative, while tests/dev leave it unset → :disabled → the
  # GenServer isn't started, keeping the supervisor lean.
  #
  # B-080: this used to also require a separate `:start_haproxy_deriver`
  # opt-in flag (default false). That was a footgun — any build/config
  # path that didn't set it left HAProxy with no self-healing, so stale
  # backends 503'd after every swap (cafemanager/blog/ops_center all hit
  # this on 2026-06-03). The deriver is now the standard path for every
  # project, so the redundant flag is gone; the mode is the only gate.
  defp haproxy_deriver_child do
    if HAProxyDeriver.mode() == :disabled do
      []
    else
      [HAProxyDeriver]
    end
  end

  # B-022 (partial): pg_notify listener for the promote_intent trigger.
  # Disabled in test — tests drive the Ash after_action path directly and
  # don't need a live Postgrex.Notifications connection.
  defp intent_notification_listener_child do
    if Application.get_env(:ops_center, :start_intent_notification_listener, true) do
      Logger.info("[B-022] IntentNotificationListener starting — Postgres NOTIFY listener for promote_intent trigger")

      [OpsCenter.ControlPlane.IntentNotificationListener]
    else
      Logger.info("[B-022] IntentNotificationListener disabled (test mode)")
      []
    end
  end

  @doc false
  def oban_child do
    # B-1466 (OTP-01): the standby decision is deferred to START time. The
    # children list is built before Supervisor.start_link/2 runs, so the old
    # `{Oban, oban_opts(StandbyCheck.standby?())}` queried a not-yet-started
    # Repo and always fell back to "primary" via the rescue. Listing Repo
    # earlier does not change list-BUILD order — the trap. ObanStarter starts
    # after OpsCenter.Repo, so StandbyCheck sees a live Repo.
    %{
      id: Oban,
      start: {OpsCenter.Startup.ObanStarter, :start_link, [[]]},
      type: :supervisor
    }
  end

  @doc false
  # B-5196: the read replica, only when REPLICA_DATABASE_URL configured it.
  # A replica that cannot be reached at boot does not stop the start: its
  # connections retry in the background and OpsCenter.ReadRepo reads from the
  # primary meanwhile.
  def replica_repo_child do
    if OpsCenter.ReplicaRepo.configured?(), do: [OpsCenter.ReplicaRepo], else: []
  end

  @doc false
  def monitor_bootstrap_child do
    if Application.get_env(:ops_center, :start_monitor_bootstrap, true) do
      [OpsCenter.Startup.MonitorBootstrap]
    else
      []
    end
  end

  @doc """
  Build Oban's start options. Public + pure (takes the standby flag) so the
  peer policy is unit-testable without a live cluster or DB.

  B-088: the leader is elected over distributed Erlang (`Oban.Peers.Global`),
  never the database. The default `Oban.Peers.Database` keeps leadership by
  periodically writing to `oban_peers`; on 2026-06-04 a Patroni failover left
  this connection pinned to a read-only standby, those writes raised
  `:feature_not_supported` ("cannot access temporary or unlogged relations
  during recovery"), the `Oban.Peer` gen_server crashed, and that single
  subsystem error escalated to `application: :ops_center exited: :shutdown`
  on both replicas in a crash-loop. Global elects without touching the DB, so
  a read-only window degrades (jobs fail and retry) instead of taking the
  whole control plane down — manifest §1.5 (self-healing).
  """
  @spec oban_opts(boolean()) :: keyword()
  def oban_opts(standby?) when is_boolean(standby?) do
    base =
      :ops_center
      |> Application.fetch_env!(:ash_domains)
      |> AshOban.config(Application.fetch_env!(:ops_center, Oban))
      # Re-assert Global in case AshOban.config didn't carry the config key
      # through; this is the authoritative source of the peer policy.
      |> Keyword.put(:peer, Oban.Peers.Global)

    if standby? do
      # Defense-in-depth (B-066): a node already in recovery at boot takes no
      # leadership at all. With Global this is no longer required to avoid the
      # crash, but it keeps a known read-only node from running leader-only
      # plugins (Cron) until it is promoted or its pool is re-pointed.
      Logger.info("Oban: starting without peer (Postgres standby detected at boot)")
      Keyword.put(base, :peer, false)
    else
      base
    end
  end

  # B-011: re-emit Postgrex pool checkout events under the ops_center
  # namespace for SliWindow per-pool checkout latency tracking.
  # The event name is preserved in `event_name` for routing; metadata
  # includes the repo module.
  @doc false
  def handle_db_checkout(event_name, measurements, metadata, _config) do
    duration_ms = Kernel.round(Map.get(measurements, :duration, 0) / 1_000_000)

    :telemetry.execute(
      [:ops_center, :db, :pool_checkout],
      %{duration: duration_ms},
      %{repo: metadata.repo, event: event_name, result: metadata.result}
    )
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    OpsCenterWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end

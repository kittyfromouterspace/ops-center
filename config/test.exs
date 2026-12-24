import Config

alias Ecto.Adapters.SQL.Sandbox

config :ash, policies: [show_policy_breakdowns?: true], disable_async?: true

config :bcrypt_elixir, log_rounds: 1

# Print only warnings and errors during test
config :logger, level: :warning

config :ops_center, Oban, testing: :manual

# B-011: Control-plane pool shares the same database in test but is
# disabled (queries fall through to the main repo's sandbox). The
# config is still needed so the pool process doesn't crash on init.
config :ops_center, OpsCenter.ControlPlaneRepo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "ops_center_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Sandbox,
  pool_size: System.schedulers_online() * 2

# In test we don't send emails
config :ops_center, OpsCenter.Mailer, adapter: Swoosh.Adapters.Test

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :ops_center, OpsCenter.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "ops_center_test#{System.get_env("MIX_TEST_PARTITION")}",
  types: OpsCenter.PostgrexTypes,
  pool: Sandbox,
  pool_size: System.schedulers_online() * 2

# Cloak Vault encryption key for tests
config :ops_center, OpsCenter.Vault,
  ciphers: [
    default:
      {Cloak.Ciphers.AES.GCM, tag: "AES.GCM.V1", key: Base.decode64!("tw0wUg3IY5rglYDyudVy90TyAbFUHsDGQuxsQsNWRHk=")}
  ]

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :ops_center, OpsCenterWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  # B-4729 scrub: env-first, obviously-fake test fallback (no real secret in tree).
  secret_key_base:
    System.get_env("SECRET_KEY_BASE") ||
      "test-only-insecure-secret-key-base-do-not-use-in-production-0123456789abcdef",
  server: false

# B-16: boot tokens commit in their own transaction in production. Under the
# SQL sandbox every process shares the test's connection, so a second process
# would deadlock on the caller's transaction: insert inline here.
config :ops_center, :boot_token_own_transaction, false

# A guaranteed-dead coding-agent URL so an un-stubbed test fails fast on
# connect instead of hanging on DNS. Individual tests stub the HTTP layer via
# :coding_agent_http_opts.
config :ops_center, :coding_agent_url, "http://127.0.0.1:1"

# B-011: In test the control-plane pool is disabled so GenServers
# that set `put_dynamic_repo(ControlPlaneRepo)` fall through to the
# main repo's sandbox. This avoids the sandbox ownership dance across
# two pools.
config :ops_center, :control_plane_pool, false

# B-1011: the divergence recorder is leader-gated in production so `sweep/2` has a
# single writer. There is no Oban peer in test, so a leader-gated writer would be
# permanently inert and the recorder would be untestable — the very failure mode
# (a guard that silently disables the thing it guards) this table exists to surface.
config :ops_center, :converger_divergence_writer, :any

# A non-zero compute pool so cost-allocation tests exercise the split.
config :ops_center, :cost_allocation, compute_pool: 260

# B-21: cron changes push the edge deny map from a detached task; tests call
# the sync functions directly instead (no sandbox owner in a detached task).
config :ops_center, :cron_edge_sync_on_change, false
# B-43: tests that exercise the intent -> cron file sync trigger turn it on.
config :ops_center, :cron_file_sync_on_intent, false

# The whole /api/v1 suite shares one IP bucket (127.0.0.1); a 60/min limit
# measures test-file ordering, not the code. Throttle behaviour gets its own
# dedicated tests.
config :ops_center, :disable_rate_limit, true
config :ops_center, :github_webhook_secret, "test-webhook-secret"

# Serving-index prefixes the Meilisearch sync check counts in tests.
config :ops_center, :meili_serving_index_prefixes, ["docs_", "gold_"]

# B-3256: in prod only the Oban peer leader runs the reconciler Loop. Tests have no
# peer, so evaluate everywhere unless a test drives the gate (:reconciler_leader_check).
config :ops_center, :reconciler_leader_only, false
# B-5059: tests call OpsCenter.Addons.refresh/0 themselves.
config :ops_center, :start_addon_monitor, false

# Convergers (B-627/B-628) exercise their pure diagnose logic in tests; the live
# runner (RPC + host_facts read loop) stays off.
config :ops_center, :start_convergers, false
# B-022: IntentNotificationListener opens a live Postgrex.Notifications
# connection. Disabled in test — tests exercise the Ash after_action path
# directly and don't need a pg_notify subscription.
config :ops_center, :start_intent_notification_listener, false

# B-1466 (OTP-01): the monitor bootstrap is a supervised child that would
# run start_all against the sandbox in a foreign process at test boot
# (5x1s sleep-retry) — gated off; its regression tests drive the child
# directly.
config :ops_center, :start_monitor_bootstrap, false
# OauthClients would write static client rows into the sandbox at boot for
# whatever the parent process env holds; its tests drive `reconcile` directly.
config :ops_center, :start_oauth_clients, false
config :ops_center, :start_peer_health, false

# Tests start their own Reconciler.Loop instances. The global one would
# react to PubSub from sandboxed transactions and try to persist
# decisions for rows that were rolled back.
config :ops_center, :start_reconciler_loop, false
config :ops_center, :start_topology_address_cache, false

# B-3314: mission tab loads run on the LiveView process in tests (instead of
# Task.Supervisor) so the shared SQL sandbox connection is never used from two
# processes at once. The tagged message and loading flags are identical.
config :ops_center, :tab_load_inline, true

# B-46: tests call OpsCenter.BackgroundProcesses.Sync.run/1 directly with a fake host.
config :ops_center, background_process_sync_on_change: false

config :ops_center,
  token_signing_secret: System.get_env("TOKEN_SIGNING_SECRET") || "test-only-insecure-token-signing-secret",
  oauth2_issuer_url: "http://localhost:4002",
  oauth2_resource_url: "http://localhost:4002/api/v1",
  oauth2_signing_secret: System.get_env("OAUTH2_SIGNING_SECRET") || "test-only-insecure-oauth2-signing-secret"

# Test sandboxes have neither a Fusebox-written boot token nor a reachable
# OpsCenter. Left at the /run/ops defaults, OpsCenter.Runtime.Application's boot-time
# OpsCenter.Runtime.Secrets.bootstrap!/0 finds a stray OPS_CENTER_URL, treats it as
# activated, and crash-loops the whole suite against an unreachable host.
# Repoint both paths somewhere nonexistent: token_present?/0 then fails the
# File.read and bootstrap! is a documented silent no-op (legacy env-file mode).
# Under /nonexistent, not /tmp: nobody can plant a token there (review nit).
config :ops_center_runtime, OpsCenter.Runtime.Secrets,
  token_path: "/nonexistent/ops-center-test/boot-token",
  endpoint_path: "/nonexistent/ops-center-test/endpoint"

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

config :recollect,
  # Recollect's fire-and-forget refine tasks get their own supervisor in test,
  # so DataCase can kill them before the sandbox owner stops. On the shared
  # app supervisor they outlived the test that started them and broke the
  # next sync test's connection (flaky DBConnection "owner exited").
  task_supervisor: OpsCenter.Test.RecollectTasks,
  embedding: [
    provider: OpsCenter.Support.RecollectEmbeddingProvider,
    credentials_fn: fn -> %{mock: true, dimensions: 1536} end,
    dimensions: 1536,
    mock: true
  ],
  extraction: [
    provider: Recollect.Extraction.LlmJson,
    llm_fn: fn _messages, _opts -> {:ok, ~s({"entities":[],"relations":[]})} end
  ]

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

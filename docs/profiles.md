# Framework profiles

A project's `stack` selects how OpsCenter builds it, which env it gets,
and how it runs. The reconciler/swap/health machinery is stack-agnostic;
everything stack-shaped lives in three places: builder pipeline
(ops-center-builder), `EnvBuilder` profiles (here), and the guest
`bin/<slug>` contract (below).

| Stack | Family | Default port | DB engine default | Guest runtime | Console logs |
|---|---|---|---|---|---|
| `:phoenix` | elixir | 4000 | postgresql | OTP release (unchanged) | system |
| `:otp` | elixir | 4000 | postgresql | headless BEAM, heartbeat health | system |
| `:laravel` | php | 8080 | mariadb | Alpine phpNN for the PHP pin (fpm+nginx or FrankenPHP) | all |
| `:php_plain` | php | 8080 | mariadb | Alpine phpNN for the PHP pin (no framework) | all |
| `:flask` | python | 8000 | postgresql | python image, gunicorn | all |
| `:nextjs` | node | 3000 | mariadb | node22 musl, `next start` standalone | all |
| `:static` | — | 8080 | none | nginx in guest, platform start script and heartbeat (B-5432) | all |
| `:custom` | — | 4000 | by `config["db_engine"]` | BYO builder + contract | all |

**PHP version.** Pin it in the project's `.tool-versions`, like Erlang,
Elixir and Node: `php 8.3` or `php 8.3.36`. The major.minor version picks
Alpine's `phpNN` package set (8.2, 8.3 and 8.4 on Alpine 3.21/3.22) for the
build and the guest; Alpine sets the patch level. Without a pin, 8.4. The
build agent stages the pin under asdf, so `php` and Composer scripts run the
pinned version; in the guest, `php` and `php-fpm` point at it, so start
scripts call `php` and `php-fpm` without a version suffix.

**HTTPS behind HAProxy (PHP).** HAProxy on the hosts terminates TLS and
balances a project across its VMs on every host, so a request reaches the
guest as plain HTTP, from the host's bridge gateway or, for a VM on another
host, from the sending host's WireGuard address. Let the guest's nginx say
what is true for every request: `fastcgi_param HTTPS on` (after the
`fastcgi_params` include), and `set_real_ip_from` the installation's internal
ranges with `real_ip_header X-Forwarded-For` for the client address. Laravel
then sees https from the first line of the request, also in service
providers that run before its TrustProxies middleware, and the app needs no
`TRUSTED_PROXIES` list. The reference is
`shim-examples/laravel-nginx.conf` (defaults `172.20.0.0/16` and
`10.80.0.0/16`; adjust them if the inventory uses other ranges). A partial
`TRUSTED_PROXIES` instead gives `http://` URLs on some requests, which the
browser blocks as mixed content.

`:phoenix` is the default every pre-profile project already is; its env
output is byte-identical to the pre-profile core map.

**Console logs** (B-5179): how much of the VM's serial console Fusebox sends
to the log store. `all`: every line. `system`: everything except the app's
own logger lines (time + `[level]`), so kernel messages, start-script output
and crash output arrive without duplicating logs the app already ships.
`off`: nothing (the console stays on the host). BEAM stacks ship their own
logs and default to `system`; for every other stack the console is the only
log path, so it defaults to `all`. Forwarded lines are stripped of ANSI codes
and redacted (best effort). Override per project with
`config["console_logs"]` (`"all"`, `"system"` or `"off"`). Takes effect at
the VM's next start.

## Env profiles (EnvBuilder)

Core keys per stack (bindings, heartbeat, platform URLs, observation
vars are stack-agnostic and always present):

- **phoenix/otp**: `PHX_SERVER`, `PHX_HOST`, `PORT`, `SERVER_NAME`,
  `SYSLOG_HOST`, `VICTORIALOGS_URL` + BEAM cluster (`RELEASE_NODE`,
  `CLUSTER_NODES`, cookie…).
- **laravel**: `APP_ENV` from the project's environment (below), `APP_URL`, `LOG_CHANNEL=opscenter`
  (the channel comes from the PHP runtime; UDP syslog to `SYSLOG_HOST`),
  `PORT`, `SERVER_NAME`, `SYSLOG_HOST`, `VICTORIALOGS_URL`. DB as
  discrete `DB_CONNECTION=mysql`, `DB_HOST` (fc-gateway MariaDB
  frontend), `DB_PORT=3306`, `DB_DATABASE`, `DB_USERNAME`, `DB_PASSWORD`
  **plus** `DATABASE_URL=mysql://…` for URL-native tooling.
- **php_plain**: laravel's DB keys plus `DB_SERVER`/`DB_NAME` shim names
  for getenv-bridged constants-style apps.
- **nextjs**: `NODE_ENV=production`, `HOSTNAME=0.0.0.0`, `PORT`,
  `DATABASE_URL=mysql://…` (Prisma).
  - `NEXT_PUBLIC_*` values are inlined into the client bundle at **build**
    time, so set them in the project's plain config: the builder passes
    config keys with that prefix to `npm run build`. They ship to every
    browser, so they must never hold a secret.
  - With Prisma, the artifact carries `prisma/schema.prisma`,
    `prisma/migrations` and the Prisma CLI. The guest has no `npx`, so the
    reference shim migrates with
    `node node_modules/prisma/build/index.js migrate deploy`.
  - The project ships its own `bin/<slug>` and `bin/migrate`: the artifact
    copies the repository's `bin/` with its modes (builder, B-12). Start from
    `shim-examples/nextjs.sh`; the host runs `bin/migrate` as its own file.
  - The builder refuses a build whose Prisma engines do not include
    `linux-musl-openssl-3.0.x` (the guest's platform).
- **flask**: `PYTHONUNBUFFERED=1`, `PORT`, `DATABASE_URL` with the
  scheme for its engine (`postgresql://` default, `mysql://` when
  `db_engine` says mariadb).
- **static**: `PORT`, `SERVER_NAME` only (plus the heartbeat variables every
  stack gets).

**Static sites (B-5432).** The repository needs only its pages: `public/`
when present, else the tree root, with an `index.html`. When it ships no
executable `bin/<slug>`, the build writes the platform start script there:
nginx on `PORT`, `/health` answering `ok`, no folder listings, `bin/` and dot
files not served. The same script sends the in-VM heartbeat: every 30 s (3 s
until nginx is up) it asks `/health` and, only when nginx answers, posts to
`HEARTBEAT_ENDPOINT`. Without that heartbeat the control plane would hold the
site at `await_heartbeat`. A repository that ships its own `bin/<slug>` keeps
it, and then has to send the heartbeat itself.
- **custom**: generic baseline (`PORT`, `SERVER_NAME`, syslog/VL URLs).

### OPS_CENTER_STAGE: test or production (B-26)

Every stack gets `OPS_CENTER_STAGE`:

| project | OPS_CENTER_STAGE |
|---|---|
| environment `live` | `production` |
| platform project (`system`) | `production` |
| environment `test` | `test` |
| no environment | `test` |

An unmarked project counts as a test site on purpose: a forgotten setting
shows a banner on a real site, which someone notices, instead of a test site
passing for the real one. Use it, not `APP_ENV`, to decide whether to show a
TEST banner: `APP_ENV` stays `production` on unpaired projects. `Project.config`
can't override it. The edge also answers `X-Robots-Tag: noindex, nofollow`
for every project that isn't production (`haproxy_test_noindex`).

### OPS_CENTER_ENVIRONMENT and OPS_CENTER_ENV_PAIR: logs per environment (B-64)

Every stack gets them for the log shippers (opscenter-runtime 1.6.0 or
later puts them on every JSON log line as `environment` and `env_pair`):

| project | OPS_CENTER_ENVIRONMENT | OPS_CENTER_ENV_PAIR |
|---|---|---|
| test, linked to a live project | `test` | the live project's slug |
| test, no live project | `test` | (unset) |
| live, linked to a test project | `live` | its own slug |
| live, no test project | (unset) | (unset) |
| no environment, platform | (unset) | (unset) |

Neither is set where nothing would change for the project, so those env
files and config hashes stay as they were. OpsCenter answers environment
questions from its own records (`get_logs(environment:)`, alert routing),
so a line without the field is still filed correctly. `Project.config` and
bindings can't override them.

### APP_ENV and the project's environment (B-57)

For **laravel** and **php_plain**, `APP_ENV` follows the project's
environment (B-5260, `set_project_environment` or `add_project`):

| environment | APP_ENV |
|---|---|
| `test` | `staging`, or the project's `app_environment_name` |
| `live` | `production` |
| none | `production` |

- **Not overridable from config:** `APP_ENV` in `Project.config` is ignored,
  like every other derived key. `get_env` shows the value and its source.
- **Gate production-only work the framework's way:** a scheduled job
  declared with `->environments(['production'])` runs on the live project
  and not on its test copy. The same goes for `app()->environment('production')`
  checks in code.
- **Custom name:** `app_environment_name` exists for apps whose own
  convention isn't "staging" (e.g. "stage"). It is only allowed on a test
  project; live and unset projects always run as `production`. Leaving test
  clears it.
- **Warning:** Laravel config keyed on the environment name must include the
  test name, or that part of the app stays off on test. This covers Horizon's
  `environments` in `config/horizon.php` (no queue workers start without a
  matching entry), environment-specific service providers and
  `->environments([...])` lists.
- **Rollout:** changing the environment or the name changes the rendered env
  and the config hash; the normal config apply rolls it out.

The other profiles keep their environment variables in every environment:

- **nextjs:** `NODE_ENV=production`. Next.js expects production builds, and
  other values change both the build and the runtime.
- **phoenix/otp:** `MIX_ENV` is fixed when the release is built, not at
  runtime.
- **flask, static:** no equivalent variable.

DB engine resolution: `Project.config["db_engine"]`
(`"mariadb"|"mysql"|"postgresql"`) wins; else stack default above.
`Database.engine` mirrors it for monitoring/provisioning routing.
Cluster env is emitted **only** for elixir stacks. The PostgreSQL
read-replica URL remains PostgreSQL-only (MariaDB replicas sit behind
the same `:3306` frontend).

## Host services: MariaDB + Redis (roles/mariadb, roles/redis)

Modelled on Meilisearch: one quadlet container per compute host,
ZFS-backed data dir, cgroup ceilings, HAProxy frontend on the
fc-bridge gateway, peer routing over WireGuard.

- **MariaDB**: primary on compute-1, async GTID replica on compute-2.
  `mariadb_engine: mysql` runs MySQL 8.4 instead (B-5086), for apps coming
  from MySQL 8, whose `utf8mb4_0900_*` collations MariaDB cannot read.
  Guests always dial local `:3306`; replica-host frontend routes to
  the primary. Failover = fence + promote + frontend follows.
- **Automatic failover (B-31).** With MySQL and three or more members
  (compute hosts + db voters), MySQL runs Group Replication (single-primary,
  the db voter as the weight-0 third member) and Redis runs Sentinel (the
  voter's replica is never promoted). Both HAProxy frontends list every
  member over the mesh and follow `opscenter-dbcheck` (`:8011`), which
  answers 200 only for the writable primary/master. Ansible never names the
  primary. Runbook: `infrastructure/runbooks/sql-redis-failover.md`.
- **Redis**: single logical master (never active/active — queues),
  async replica, `volatile-lru` (queue keys are non-volatile and are
  never evicted), AOF persistence. Every client logs in (B-5085):
  - The role creates `opscenter-admin` (ops-center's admin calls) and `opscenter-repl` (replica to primary), and turns `default` off.
  - ops-center adds one ACL user per project on every host, then runs `ACL SAVE` into `/data/users.acl`.
  - Guests get `REDIS_USERNAME` (the project slug) and `REDIS_PASSWORD` and dial the local `:6379` frontend.
  - `REDIS_HOSTS_JSON` names each host's **direct** port (6380), because the replica's frontend forwards to the primary.
  - `REDIS_ADMIN_PASSWORD` must equal the vault's `vault_redis_admin_password`.
  - Users have `~* allcommands`, so isolation means "logged in as yourself". Use a key prefix per project; hard isolation is a Redis per project.

Provisioning is implemented (`DatabaseProvisioner` + `MariaDBAdmin`/
`RedisAdmin`, monitored by `DatabaseMonitor`'s MariaDB sweep), and the
builder ships per-stack pipelines that bundle a `.fusebox-packages`
manifest (stack defaults ∪ project `packages` file) into every
artifact — Fusebox installs/verifies it at image assembly and the
nightly prebake consumes the same list. PHP/Python runtime libs provide the
same integration as the Elixir one.

## The guest contract (every stack)

- `bin/<slug> daemon` — fork the server, write its pid to
  `/run/app.pid`, return (the non-BEAM analogue of the OTP release
  daemon; fusebox's generic restart script supervises via that
  pidfile: appear-within-60s + stable-pid checks)
- `bin/<slug> stop` — graceful stop (TERM, bounded)
- `bin/prestart` (optional, executable) — prepare runtime state that
  depends on the per-server env (Laravel `route:cache`, `view:cache`;
  not `config:cache`, which writes every secret to disk); the host runs
  `/opt/app/bin/prestart` itself, and a failure aborts the start loudly
- `bin/migrate` — idempotent, advisory-locked, non-zero exit on real
  failure (`artisan migrate --force`, `prisma migrate deploy`,
  `flask db upgrade`, DDL bundle for php_plain). The host runs
  `sh /opt/app/bin/migrate` on the first VM of a version; for non-BEAM
  stacks a non-zero exit stops the start
- `GET /health` on the project port (or heartbeat health strategy for
  portless workers)
- Background processes (queue workers, Horizon, websocket servers) are
  declared in OpsCenter, not started by the shim: see
  [background-processes.md](background-processes.md) (B-46). The guest
  supervisor runs each `argv`, restarts it, stops it gracefully with
  its own signal and grace before the app's `stop`, and reports its
  state; `replicas: one` runs it on exactly one replica. The shim's
  `daemon` starts only the HTTP-facing service and its runtime loops
  (heartbeat, metrics). The Laravel scheduler is not a background
  process: declare one command cron, `php artisan schedule:run` every
  minute (`timeout_s: 120`, `overlap: allow`; see docs/crons.md), and the
  control plane runs it in exactly one VM. `onOneServer()` is then
  unnecessary but harmless; `withoutOverlapping()` still needs a shared
  cache (`CACHE_STORE=redis`), because consecutive runs can land on
  different VMs.

Reference shims live in
`infrastructure/firecracker_image/files/shim-examples/`. Fusebox image
assembly verifies the layout per stack (laravel: front controller +
artisan; nextjs: `server.js`; flask: configured entry/`wsgi.py`/`app.py`;
static: `index.html`; custom: operator contract, unchecked) and the
actuator passes `stack`/`flask_entry` through `apply_version`.
- Framework integration libs provide sealed-secret bootstrap, heartbeat
  (`migrations_pending`, `drain_safe`), health, metrics and log shipping:
  Elixir `ops_center_runtime`, Python `opscenter-runtime`, and PHP
  `ops-center/runtime`. The PHP package is not on Packagist; install it from
  its split repository (https: the builder fetches over https only):

  ```json
  "repositories": [
      { "type": "vcs", "url": "https://github.com/kittyfromouterspace/opscenter-runtime-php" }
  ],
  "require": { "ops-center/runtime": "^1.1.2" }
  ```

  Laravel: `\OpsCenter\Runtime\Bootstrap::run();` as the first line of
  `bootstrap/app.php`; the auto-discovered provider adds `/health`, the
  `opscenter` log channel and `opscenter:heartbeat` / `opscenter:metrics`.
  The reference shim (`shim-examples/laravel.sh`) starts everything under
  `vendor/bin/opscenter-runtime-exec`, so bundle secrets are fetched once
  and reach fpm and the workers.

### Role and capability env

When a VM has a role (from its placement, or pinned by the deployment's
`:project_env_profiles` config) the guest receives:

- `APP_ROLE` — the node's role, e.g. `web`, `ingest`, `build`.
- `APP_CAPS` — optional comma-separated additive capabilities.
- `PLACEMENT_NAME` — only for a non-default placement.

Apps derive behaviour from these rather than from per-slug flags. A
deployment migrating from older app-specific names can dual-emit them with
`config :ops_center, :legacy_role_env, role: [...], caps: [...]` (off by
default).

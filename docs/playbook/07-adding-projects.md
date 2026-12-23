# 07 — Adding a New Project

**Audience:** an agent (or operator) onboarding a new Elixir/Phoenix project into the fleet.

**Goal:** at the end, the project runs the way `example_app` runs today — on both servers, behind HAProxy, BEAM-clustered, self-reporting, self-healing.

**Supersedes:** the older `docs/onboarding-new-project.md` and `docs/adding-a-project.md` (both removed; their incident-narrative content moved to `docs/incidents/` (incident reviews live in the operator's mgmt fork, not shipped in this repo)).

**Authority:** [00-principles.md](00-principles.md) and [01-hard-rules.md](01-hard-rules.md). If the procedure here disagrees with the manifest, the manifest wins.

---

## What "running like a tenant project" means

After every phase passes, the project will:

1. Have a `BuildArtifact` row promoted to `ProjectIntent.desired_version` by webhook → build → reconciler.
2. Run one Firecracker VM per `target_servers` entry, named `<slug>-<12 hex of artifact hash>`.
3. Be load-balanced via HAProxy on both bare-metal hosts; `HAProxyDeriver` in `:authoritative` mode keeps the backends in sync.
4. Have a dedicated PostgreSQL DB + user with HA via Patroni, accessed through PgBouncer.
5. Form a fully-connected Erlang cluster between its replicas **over fc-bridge IPs routed via wg0** (the new WireGuard-only path; per-project VXLAN is retired as of 2026-05-23 for tenant projects).
6. Self-report `health` + `cluster_peers` via `OpsCenter.Runtime.HeartbeatSender` (started transitively by depending on `ops_center_runtime ≥ 0.4.0`).
7. Be visible on `/drift` with green health on both replicas, non-empty `cluster_peers`.
8. Survive fusebox restarts, host reboots, and the periodic orphan-tap sweep.

If any of those fails, go back to the failing phase.

---

## Phases at a glance

| Phase | Outcome |
|---|---|
| Pre-checks | Hosts and tooling are healthy enough to start |
| 1 | Allocations picked (no conflicts with existing projects) |
| 2 | Project repo satisfies the BEAM contract |
| 3 | Ansible config applied (DB, vault, inventory) |
| 4 | GitHub deploy key + webhook configured |
| 5 | OpsCenter `Project` + `ContainerBinding` rows exist |
| 6 | First successful deploy through the pipeline |
| 7 | All eight verification checks pass |

---

## Pre-checks

Run these before starting. Anything failing → fix infrastructure first; don't onboard around broken state.

```bash
# Both hosts reachable
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h 'hostname; uptime' || echo "$h DOWN"
done

# Fusebox running on both, current
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    'systemctl is-active fusebox && /opt/fusebox/bin/fusebox --version 2>&1 | head -1'
done

# OpsCenter VMs serving
curl -m 5 -sk -o /dev/null -w "ops-center: %{http_code}\n" https://ops-center.example.com/health

# Build VM up (server1 only)
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 'fusebox-ctl list | grep build-agent'

# Patroni healthy
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'patronictl -c /etc/patroni/patroni.yml list 2>&1 | tail -5'
```

Expected: every command succeeds; one Patroni leader + one replica streaming.

---

## Phase 1 — Pick allocations

**Ask the operator which name to use as the canonical slug before proceeding.** The slug is the OpsCenter identity (`Project.slug`); it may differ from the GitHub repo name, the release binary, and the Ansible key. Establish all four:

| Identity | Convention | Example |
|---|---|---|
| `slug` | OpsCenter identity; should match the Elixir app name | `blog` |
| `release_name` | Release binary name; can differ from slug | `blog` |
| `ansible_key` | Key in `<inventory>/group_vars/all.yml` | `blog` |
| `github_repo` | GitHub repository | `your-org/blog_app` |

Then claim values from `<inventory>/group_vars/all.yml`:

| Resource | Range | Notes |
|---|---|---|
| `dnat_port` | 4012–4099 | Used for cross-server HAProxy peer-backend health checks |
| `release_name` | underscore form of slug | e.g. `example_app` |
| `release_cookie` | `<slug>_cookie` default | Or supply a custom one |
| `database` | matches slug | |
| `memory_mb` | 512 / 1024 / 2048 | Heavy Phoenix apps want 2048 |

**No `network_id` allocation** — as of 2026-05-23 new tenant projects do NOT get a per-project VXLAN. The EnvBuilder's WireGuard-only branch (when `project.network_id` is nil) derives `RELEASE_NODE` and `CLUSTER_NODES` from fc-bridge pool IPs.

**No `vm_ip` allocation** — IPs come from the hash-derived pool (`NetworkPool.resolve_ip`). Watchdog-managed static IPs are an ops_center-only escape hatch. Run `mix ops_center.network_pools.backfill` after creating the project so it gets a correctly-sized `ServerNetworkPool` on every server it targets (the hourly `NetworkPoolBackstop` also creates/right-sizes it, but doing it explicitly at onboarding avoids the first-deploy window). The block is sized from the project's co-located placement count — a single-placement project gets a `/29` (6 usable), a 2-placement co-located project a `/28` (14) — so it always covers old+new-during-swap plus rapid-redeploy headroom (B-463). A placement with neither a pool nor a static `vm_ip` now **fails closed** (`:no_ip` on /drift) instead of self-deriving an unreserved, collision-prone address.

**Boot-time grace.** If the app's cold boot is >60s (heavy WebAuthn validation, many secrets, large compile-on-boot), set `ProjectIntent.health_check_grace_seconds` larger than 90s in Phase 5. Default 90s suits ~46s boots with headroom.

**Done when:** you have an unused slug + dnat_port + release_name and the operator has agreed.

---

## Phase 2 — Project repo

The repo must satisfy the BEAM contract below. Easiest path: clone the `example_app` skeleton or copy the relevant files.

### 2.1 `mix.exs` — ops_center_runtime dep + release block

```elixir
defp deps do
  [
    # ... your app deps ...
    {:ops_center_runtime, github: "your-org/ops_center_runtime"}
  ]
end

defp releases do
  [
    my_project: [
      applications: [my_project: :permanent],
      steps: [:assemble, :tar],
      validate_compile_env: false
    ]
  ]
end
```

`ops_center_runtime 0.4.0+` ships **two** GenServers as transitive children — `Cluster.Connector` (reads `CLUSTER_NODES`, retries `Node.connect/1`) and `HeartbeatSender` (posts `health` + `cluster_peers`). You don't start either yourself. `mix.lock` MUST resolve a ops_center_runtime at or after `df8f742` AND **`e18ed02`** (the 2026-05-22 fix for `:ssl_not_started` during HTTPS bootstrap).

### 2.2 `rel/vm.args.eex` — distribution port range; NO unconditional heart

```text
## Clustering: restrict Erlang distribution port range. Static, baked at build time.
-kernel inet_dist_listen_min 9100
-kernel inet_dist_listen_max 9155

## DO NOT add `-heart` here. The 2026-05-11 outage was caused by unconditional
## `-heart` in vm.args: bin/<release> eval (which bin/migrate execs) inherits
## it, and on the eval BEAM's clean exit heart re-execs HEART_COMMAND 5s
## later, spawning a phantom daemon that holds the EPMD name forever.
##
## Heart is enabled per-command from rel/env.sh.eex (daemon*/start* only).
```

### 2.3 `rel/env.sh.eex` — heart gated; distribution timeout

```sh
#!/bin/sh

# Bind Erlang distribution to the cluster IP (eth0 on fc-bridge, since 2026-05-23).
case $RELEASE_COMMAND in
  start*|daemon*)
    if [ -n "${CLUSTER_IP:-}" ]; then
      DIST_INTERFACE=$(echo "$CLUSTER_IP" | sed 's/\./,/g')
      export ELIXIR_ERL_OPTIONS="-kernel inet_dist_use_interface {${DIST_INTERFACE}}"
    fi
    # WireGuard cross-host RTT can spike; give distribution a 10s connect timeout.
    export ELIXIR_ERL_OPTIONS="${ELIXIR_ERL_OPTIONS:+$ELIXIR_ERL_OPTIONS }-kernel inet_dist_connect_timeout 10000"
    ;;
esac

# Heart: gate to long-running invocations. eval/migrate/rpc run heartless.
# HEART_COMMAND is set in /etc/firecracker/<slug>.env by EnvBuilder. Manifest §5.1 #18.
case $RELEASE_COMMAND in
  daemon*|start*)
    export ELIXIR_ERL_OPTIONS="${ELIXIR_ERL_OPTIONS:+$ELIXIR_ERL_OPTIONS }-heart"
    ;;
esac
```

### 2.4 `lib/my_project/application.ex` — supervision tree

```elixir
def start(_type, _args) do
  children = [
    MyProject.Repo,
    {Phoenix.PubSub, name: MyProject.PubSub},
    {Oban, Application.fetch_env!(:my_project, Oban)},
    # ... your app-specific workers ...
    MyProjectWeb.Endpoint
  ]
  Supervisor.start_link(children, strategy: :one_for_one, name: MyProject.Supervisor)
end
```

**Do NOT add** `MyProject.HeartbeatSender` or `MyProject.ClusterSupervisor` — `ops_center_runtime` supplies both. No `libcluster` dep.

If your codebase has an older inline `HeartbeatSender`, delete it once `mix.lock` shows ops_center_runtime ≥ 0.4.0. Two senders = double heartbeats (harmless but noisy).

#### System binaries (a `packages` file) — and the ChromicPDF/Chrome trap

If the app shells out to a system binary (e.g. `pdftotext`, `chromium`), add a
top-level **`packages`** file listing the **Alpine `apk`** names (the VM rootfs
is musl/Alpine, not Debian) — fusebox's image-inject installs them into the VM
image at deploy. Without it the binary is simply absent on the running VM (see
[[B-136]]); size the VM disk for it (`disk_size_mb` — chromium + deps + fonts is
~0.6 GB). Fonts must be explicit (`font-noto` + `ttf-freefont` for Latin) or
rendered PDFs have no glyphs.

⚠ **Chrome/Chromium (ChromicPDF) MUST be started with `no_sandbox: true`.** The
app runs as **root** in a minimal Firecracker VM with no user namespaces and no
setuid `chrome-sandbox`, so a bare `[ChromicPDF]` child launches chrome, chrome
dies instantly ("Chrome has stopped or was terminated by an external program"),
ChromicPDF's connection GenServers crash, and the **whole OTP app heart-restart
loops** — apex/health 000 while the heartbeat still reads `ok` (it catches the
brief up-windows). Start it as:

```elixir
{ChromicPDF, no_sandbox: true, chrome_args: "--disable-dev-shm-usage --disable-gpu"}
```

(`--disable-dev-shm-usage` avoids chrome's default `/dev/shm` tmpfs ≈ half-RAM
blowing up — the same VM-tmpfs trap.) other_app `ac1340d5a`, 2026-06-16.

### 2.5 `config/runtime.exs` — production runtime config

```elixir
if System.get_env("PHX_SERVER") do
  config :my_project, MyProjectWeb.Endpoint, server: true
end

if config_env() == :prod do
  OpsCenter.Runtime.Secrets.bootstrap!()  # boot-token bundle; no-op in env-file mode

  config :my_project, MyProject.Repo,
    url: System.fetch_env!("DATABASE_URL"),
    pool_size: 20,
    queue_target: 200,
    queue_interval: 2000,
    socket_options: []

  host = System.fetch_env!("PHX_HOST")

  config :my_project, MyProjectWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: String.to_integer(System.get_env("PORT", "4000"))],
    secret_key_base: System.fetch_env!("SECRET_KEY_BASE"),
    check_origin: ["https://#{host}"],
    force_ssl: [hsts: true, max_age: 31_536_000]

  config :ops_center_runtime,
    auth_token: System.fetch_env!("UPGRADE_AUTH_TOKEN"),
    pubsub: MyProject.PubSub,
    otp_app: :my_project,
    release_lib: "/opt/app/lib",
    health_path: "/health",
    metrics_path: "/metrics"
    # health_checks defaults to []; since ops_center_runtime 0.5.0, custom
    # checks are :informational by default and won't influence the
    # HTTP status. Register checks for observability only; if you
    # genuinely want strict readiness, add: custom_checks_mode: :strict
end
```

**Hard rule — `/health` answers exactly ONE question: is Phoenix bound?** See [03-self-healing.md](03-self-healing.md) P6. Since `ops_center_runtime 0.5.0` (2026-05-25), custom checks are informational-by-default — they appear in the `checks` map of the response body but don't flip the top-level `status` or HTTP code. You can register a DB check for observability without risking the 2026-05-18-class outage; the structural fix is now the safe default. Only set `custom_checks_mode: :strict` if you genuinely want a readiness probe.

### 2.6 `config/prod.exs`

```elixir
import Config

config :logger, :default_handler,
  formatter: {LoggerJSON.Formatters.Basic, metadata: :all}

config :logger, level: :info

config :my_project, MyProjectWeb.Endpoint,
  cache_static_manifest: "priv/static/cache_manifest.json"
```

`logger_json` is mandatory — VictoriaLogs needs structured logs to parse.

### 2.7 `rel/overlays/bin/migrate` + `lib/my_project/release.ex`

```sh
#!/bin/sh
set -eu

cd -P -- "$(dirname -- "$0")"
exec ./my_project eval MyProject.Release.migrate
```

**The `bin/migrate` overlay MUST be committed executable (`git update-index --chmod=+x rel/overlays/bin/migrate`, mode `100755`).** Fusebox's generic start path historically gated migrations on `[ -x /opt/app/bin/migrate ]`, so a `100644` file silently skipped migrations on every deploy (cafemanager, 2026-06-03). It also must `cd` to its own dir before exec'ing the release binary — the start path runs it with CWD `/root`, not `/opt/app`.

```elixir
defmodule MyProject.Release do
  @app :my_project

  def migrate do
    load_app()
    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  defp repos, do: Application.fetch_env!(@app, :ecto_repos)
  defp load_app do
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
```

The deploy orchestrator runs `bin/migrate` before starting the daemon.

### 2.8 `.tool-versions`

```
erlang 28.5
elixir 1.19.5-otp-28
nodejs 22.11.0
```

The build VM's setup-toolchain script pre-stages nodejs 22 / 22.11.0 / 22.14.0 as symlinks to the Alpine system node (musl, not the glibc binaries from nodejs.org). Add `nodejs` to `.tool-versions` even if your project has no JS — the fallback exists, but explicit is better.

### 2.9 Verify locally

```bash
mix deps.get
mix compile --warnings-as-errors
mix format --check-formatted
MIX_ENV=test mix test
```

**Done when:** four commands exit 0, no inline HeartbeatSender in the supervision tree, `config/prod.exs` has `logger_json`, `/health` doesn't touch the DB.

---

## Phase 3 — Ansible config

### 3.1 `<inventory>/group_vars/all.yml`

Add to `projects:` (alphabetical):

```yaml
projects:
  my_project:
    repo_name: "my_project"
    branch: "main"
    domain: "myproject.example.com"
    database: "my_project"
    memory_mb: 512
    cpu_units: 1
    health_path: "/health"
    port: 4000
    dnat_port: <40NN>                  # from Phase 1
    release_module: "MyProject.Release"
    release_name: "my_project"
    target_servers:
      - server1
      - server2
```

Add the DB user + database (in `all.yml` or a dedicated `postgres.yml`):

```yaml
users:
  - name: my_project
    owner: my_project

databases:
  - name: my_project
    owner: my_project
    password: "{{ vault_postgres_my_project_password }}"
```

### 3.2 `<inventory>/hosts.yml`

Add the DNAT rule per server (used for cross-server HAProxy peer-backend checks):

```yaml
server1:
  firewall_dnat_rules:
    - { dst: "10.80.1.1", dport: <40NN>, to: "<peer_server_fc_bridge_VM_IP>:4000" }

server2:
  firewall_dnat_rules:
    - { dst: "10.80.2.1", dport: <40NN>, to: "<peer_server_fc_bridge_VM_IP>:4000" }
```

**Do NOT** add `fusebox_cluster_bridges` entries for the new project — those were for per-project VXLAN bridges, which tenants no longer use.

### 3.3 `<inventory>/group_vars/vault.yml`

```bash
infrastructure/scripts/edit-vault.sh
# add:
#   vault_postgres_my_project_password: "$(openssl rand -base64 24)"
```

### 3.3.1 Where the rest of the tenant's secrets live

**Tenant secrets ALWAYS live in OpsCenter's Secret store, never in the Ansible vault.** The vault is for host-level material that exists before OpsCenter does — Patroni's superuser password, WireGuard keys, the OpsCenter bootstrap seed. Tenants are below OpsCenter in the dependency stack; by definition any secret a tenant reads can live in OpsCenter's store (`OpsCenter.Domain.Secret` + `ContainerBinding`, Cloak AES-256-GCM, delivered to the VM via the env file today and via the OpsCenter.Runtime bundle once the secrets-to-bundle migration ships).

The DB password is the **one exception by convention.** `vault_postgres_<slug>_password` lives in the vault because `infrastructure/roles/postgresql/` consumes it during DB+role creation, before OpsCenter knows the project exists. The *application's* `DATABASE_URL` is composed in OpsCenter's `EnvBuilder` from a `Secret` row carrying that same password (one carve-out tolerated, no new ones — see Playbook 06's "DB password carve-out").

So when you finish Phase 3 and move into Phase 5, **do not** keep adding `vault_<slug>_<name>` entries for `SECRET_KEY_BASE`, `UPGRADE_AUTH_TOKEN`, third-party API tokens, webhook signing keys, etc. Those all become `OpsCenter.Domain.Secret` rows in §5.1, never vault entries.

Authoritative explanation: [Playbook 06 — Secret handling](06-extending-infrastructure.md#secret-handling--ansible-vault-vs-opscenter-secret-store). Inside the OpsCenter path, the env-file-vs-bundle choice is governed by [Playbook S1](02-security.md#s1-secrets-handling--bundle-by-default-disk-only-for-non-sensitive-identifiers).

### 3.4 Apply

```bash
cd infrastructure

# 1. Create DB + user, replicate to standby
ansible-playbook playbooks/setup-postgres.yml --tags databases,users

# 2. Open nftables for the new DNAT rule (no per-project bridge needed)
ansible-playbook playbooks/harden-network.yml --limit servers

# 3. Re-render fusebox sudoers (no-op if your env already current)
ansible-playbook playbooks/apply-fusebox-role.yml --tags sudoers
```

**Done when:**
- `psql -h 172.20.N.1 -p 6432 -U my_project -d my_project -c "SELECT 1"` works from both hosts.
- The DNAT rule is visible in `nft list table inet nat`.

### 3.5 (Optional) Read-only agent query access

If you want agents to run read-only SELECT queries against this project's DB over
MCP (`run_project_query`, epic B-525, `docs/project-db-query.md`), provision a
`<slug>_ro` role and opt the project in:

1. Add a login role to `postgresql_users` in `group_vars/postgres.yml` (reuses the
   project's existing password — no new vault entry):
   ```yaml
   - name: my_project_ro
     password: "{{ vault_postgres_my_project_password }}"
     role_attr_flags: "LOGIN,NOSUPERUSER,NOCREATEDB,NOCREATEROLE,NOREPLICATION,NOINHERIT"
   ```
2. Add a grant spec to `postgresql_ro_roles`:
   ```yaml
   - name: my_project_ro
     db: my_project
     owner: my_project
     denylist: [users, sessions, api_keys, tokens]   # auth/secret tables; missing ones are skipped
     # Optional (B-3142): tables that carry credential COLUMNS inside otherwise-readable
     # rows. The task REVOKEs table SELECT and grants the explicit column list instead —
     # an allowlist, so columns added later stay hidden until listed here. Do NOT also
     # list such a table in `denylist` (the REVOKE-all task runs first; column grants
     # must win, and a denylisted table defeats them).
     column_grants:
       - table: my_project_settings
         columns: [id, name, updated_at]
   ```
3. Apply + refresh the PgBouncer userlist so the new SCRAM role can authenticate:
   ```bash
   ansible-playbook playbooks/create-databases.yml
   ansible-playbook playbooks/site.yml --tags pgbouncer   # regenerate userlist.txt + SIGHUP
   ```
4. Opt the project in (app-side allow-list — the actual on/off): set
   `Project.agent_query_enabled = true` via the Ash `:update` action (never raw SQL —
   it bypasses the after-action). Until this flag is set, the `_ro` role is inert.

**Done when:** `psql -h 172.20.N.1 -p 6432 -U my_project_ro -d my_project -c "SELECT 1"`
works AND an `UPDATE`/`INSERT` as that role is rejected (`cannot execute … in a
read-only transaction`). **ops_center is never eligible** — its DB holds
control-plane secrets and `run_project_query` hard-refuses it.

---

## Phase 4 — GitHub setup

> **Automatic since B-1206 (2026-10-26):** `GitHubProvisioner.provision/1` (the
> "Provision GitHub" action) generates the keypair, registers the public key on
> GitHub, stores the private key as the `<slug>/deploy_ssh_key` secret, and
> creates the build_agent `:bundle` binding `DEPLOY_KEY_<SLUG>` pointing at it.
> The reconciler then delivers it to the build VM. The manual steps below are
> only for a project provisioned outside that path.
>
> **For a project that already exists (B-24):** run the `setup_github` MCP tool
> (admin) with `project: <slug>`. It needs GitHub connected under Settings, with
> an account that is admin on the repo. It is safe to run again: a key or hook
> that is already there is kept. It also creates or fixes the push webhook,
> which builds on pushes to the project's branch (`webhook: false` skips it).
> The result lists deploy keys added by hand; remove those on GitHub once a
> build has cloned with the new key. To rotate: `rotate_key: true`, build once,
> then `prune_previous: true`.

Manual fallback: the `add-deploy-key` Ansible playbook:

```bash
cd infrastructure
ansible-playbook playbooks/add-deploy-key.yml -e project_slug=my_project
```

This:
- Generates `/root/.ssh/deploy_key_my_project` on the build VM (ed25519, no passphrase).
- Adds `Host github-my_project` to `/root/.ssh/config`.
- Prints the public key.

Add the public key to GitHub as a read-only deploy key:

```bash
gh repo deploy-key add - --repo <org>/<repo> --title "build-vm my_project"
```

> **⚠ Make the deploy key recreate-safe — it MUST be a `DEPLOY_KEY_<SLUG>`
> binding, not just a file on the build VM.** The build VM is an ephemeral
> Firecracker VM: a recreate (build_agent self-deploy, OOM recovery, host
> reboot, the B-202 sidecar rebake) rebuilds its rootfs from a fresh image and
> **wipes `/root/.ssh`**. build_agent re-materialises keys on *every* build from
> env: `materialize_deploy_keys/0` writes `/root/.ssh/deploy_key_<slug>` from a
> `DEPLOY_KEY_<SLUG>` env var, and `setup_github_ssh_auth/0` then writes the
> `Host github-<slug>` alias + the `url.git@github-<slug>:…insteadOf` rewrite
> from whatever key files exist. So the **private key must live as a
> build_agent `ContainerBinding`** named `DEPLOY_KEY_<SLUG>` (env var
> `DEPLOY_KEY_MY_PROJECT`, value = the PEM private key) — that is the only
> recreate-safe path. A key generated only on the running VM (the
> `add-deploy-key` playbook output, or a hand-`ssh-keygen`) survives reboots but
> **NOT a recreate**: the next build's clone then fails with
> `ssh: Could not resolve hostname github-<slug>` and the build dies at the
> `clone` step. (Hit during the 2026-06-16 other_app onboarding — the
> hand-staged key vanished when the build VM was recreated for the B-202 sidecar
> bind. See [[B-180]]/[[B-188]] for the reproducible-delivery work.)
>
> So: generate the keypair, add the **public** key to GitHub (above), and add
> the **private** key as a build_agent `DEPLOY_KEY_<SLUG>` ContainerBinding
> (Cloak secret + binding, §5.1 pattern). Then a build-VM recreate re-stages it
> automatically.

**Webhook configuration:**
```
URL:          https://ops-center.example.com/api/webhooks/github
Content-Type: application/json
Secret:       <value of GITHUB_WEBHOOK_SECRET in OpsCenter's env>
Events:       Just the push event
```

**Done when:** GitHub shows the webhook with a green tick on the most recent delivery (a ping with the right secret).

---

## Phase 5 — OpsCenter registration

### Over MCP (preferred, B-5108)

An admin API key does this without a shell on the control plane:

1. `add_project`: slug, name, repo (git URL), stack, target_servers.
   Optional: branch or tag (default `main`), port (default 4000), memory_mb,
   cpu_units, domain (default `<slug>.internal`).
2. Create the Postgres database through Ansible (B-1; the default,
   `DATABASE_PROVISIONING=ansible`). In `group_vars/postgres.yml` add the
   database (owner `<slug>`), the user `<slug>` with
   `password: "{{ vault_postgres_<slug>_password }}"` and any extensions; put
   the password into the vault; run `playbooks/create-databases.yml` (it also
   adds the database to PgBouncer). Then set the secret `<slug>/db_password`
   to the same password in the ops-center UI. ops center never generates this
   password in this mode, because it could not match the vault.
3. Open a break-glass window: `PROVISIONING_BREAK_GLASS_UNTIL` in the control
   plane's env. Then run `provision_project`. It checks that the role, the
   database owned by it and the `db_password` secret exist. If anything is
   missing it refuses with the exact steps above, before generating anything.
   Otherwise it creates the other app secrets (`SECRET_KEY_BASE`,
   `TOKEN_SIGNING_SECRET`, `CLOAK_KEY`, `RELEASE_COOKIE`) and the bindings,
   allocates the network and VM address, and marks the project provisioned.
   A refusal or failure is kept in `provisioning_error`
   (`get_project_by_slug`). A re-run keeps the existing secrets. Outside the
   window the tool is refused and logged.

   With `DATABASE_PROVISIONING=ssh` (legacy single host only) the tool
   creates the role, database, extensions and PgBouncer entry itself over
   root SSH, with `pg_extensions` from `vector`, `pg_trgm`, `citext`,
   `pgcrypto`, `hstore` or `uuid-ossp`. The playbooks' SSH hardening
   blocks that path.
4. Without a GitHub connection, add the deploy key yourself (phase 4, manual
   fallback). Then queue the first build with `build_project`: project, full
   40-hex sha, and the branch or tag it belongs to. With GitHub connected, the
   webhook does this on push.
5. If the VM needs more than the defaults (disk 512 MB, 1 vCPU), raise them
   with `set_project_resources` (B-5130): project and any of `cpu_units`,
   `memory_mb`, `disk_size_mb`. The disk only grows; fusebox never shrinks an
   image. A stack with many runtime packages (compilers, a database client,
   node) needs several GB of disk, or image assembly fails at the package
   install. The next VM start or swap uses the new values.
6. To follow releases instead of one fixed ref, set the branch to `latest`
   (B-5140). Every 2 minutes ops center lists the repo's tags with
   `git ls-remote` (over the deploy key from step 4, so no GitHub token is
   needed) and picks the newest release tag, release candidates included
   (`v1.2.0` above `v1.2.0-rc.3`). A newer tag is built automatically; the
   swap waits for a person's approval of the `apply_tag` proposal on
   /approvals. A policy auto-approval never deploys it. Reject keeps the
   running version until a newer tag comes. The intent is pinned while the
   project follows `latest`: when you switch back to a fixed branch or tag,
   unpin it too. Platform projects and `drain_when_idle` projects cannot
   follow `latest`.

### From an rpc shell

If the new project should be provisioned in one step, enqueue the worker. From an `ops_center` rpc shell:

```elixir
%{slug: "my_project", repo: "<org>/<repo>", domain: "myproject.example.com"}
|> OpsCenter.Jobs.ProvisionWorker.new()
|> Oban.insert!()
```

This handles secret generation (`DB_PASSWORD`, `SECRET_KEY_BASE`, `UPGRADE_AUTH_TOKEN`), `ContainerBinding` rows, and the SSH + GitHub side-effects.

### Manual (if neither path fits)

```elixir
alias OpsCenter.Domain.Project

{:ok, p} = Project
|> Ash.Changeset.for_create(:create, %{
     slug: "my_project",
     name: "My Project",
     target_servers: ["server1", "server2"],
     network_id: nil,                # NEW DEFAULT for tenant projects (2026-05-23)
     memory_mb: 512,
     cpu_units: 1,
     port: 4000,
     domain: "myproject.example.com",
     domains: [],
     deploy_strategy: :vm_swap,
     release_name: "my_project",
     release_cookie: "my_project_cookie",
     database_name: "my_project",
     paused: false
   }, authorize?: false)
|> Ash.create(authorize?: false)
```

**Note `network_id: nil`** — this is the new tenant default. The EnvBuilder's WireGuard-only branch will derive `RELEASE_NODE` and `CLUSTER_NODES` from the hash-derived fc-bridge pool IPs.

### 5.1 ContainerBindings

For every env var the app reads at runtime, create a binding. `DB_PASSWORD` is consumed by `EnvBuilder` to build `DATABASE_URL`. Required minimum: `DB_PASSWORD`, `SECRET_KEY_BASE`, `UPGRADE_AUTH_TOKEN`, plus anything else in `runtime.exs`.

```elixir
alias OpsCenter.Domain.{ContainerBinding, Secret}

{:ok, s} = Secret
|> Ash.Changeset.for_create(:create,
     %{name: "my_project/SECRET_KEY_BASE", value: "..."},
     authorize?: false)
|> Ash.create(authorize?: false)

ContainerBinding
|> Ash.Changeset.for_create(:create,
     %{project_slug: "my_project", env_var_name: "SECRET_KEY_BASE", secret_id: s.id},
     authorize?: false)
|> Ash.create(authorize?: false)
```

### 5.2 ProjectIntent (auto-created on first push)

You don't create `ProjectIntent` directly — the GitHub webhook handler does on the first push to `main`. If you want to dry-run before the push:

```elixir
alias OpsCenter.Domain.{Project, ProjectIntent}

{:ok, p} = Project.by_slug("my_project", authorize?: false)
ProjectIntent
|> Ash.Changeset.for_create(:upsert_for_project, %{
     project_id: p.id,
     replica_servers: ["server1", "server2"],
     # health_check_grace_seconds: 120,    # only for slow-boot apps
     paused: false
   }, authorize?: false)
|> Ash.create(authorize?: false)
```

It evaluates to `:await_artifact` until a build lands.

**Done when:**
- `Project.by_slug("my_project")` returns a row.
- Every required env var has a `ContainerBinding`.
- `ProjectIntent` exists with `replica_servers = ["server1", "server2"]`.

---

## Phase 6 — First deploy

```bash
git -C /path/to/my_project push origin main
```

**Pre-push gotcha** — verify `/var/lib/firecracker/releases/<slug>/` is `fusebox:fusebox`-owned (or absent). The build agent's `stage_tarball_to_host` writes the tarball as the `fusebox` user; a `root:root`-owned dir causes `:eacces` and the build fails silently mid-pipeline:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'ls -ld /var/lib/firecracker/releases/my_project 2>/dev/null || echo "DIR NOT YET CREATED"'
# If wrong owner:
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'chown fusebox:fusebox /var/lib/firecracker/releases/my_project'
```

Expected flow (illustrative timestamps):

```
T+0      Webhook → ProjectIntent.desired_source_ref + BuildQueue row
T+5s     BuildAgent claims, fetches, builds
T+~5min  mark_build_done → BuildArtifact :ready → PromoteIntent → desired_version set
T+250ms  Reconciler.Loop fires → :swap_start_new on server1
T+~10s   start_vm_for_version → :swap_health_check_new
T+10-90s health_check_vm probes /health (grace window)
T+~90s   Phases advance: :swap_wait_haproxy → :swap_drain → :swap_reap_old → :idle
T+~100s  server1 :converged; serial rolling deploy triggers server2
T+~200s  server2 :converged
T+~210s  Cluster.Connector forms peers via fc-bridge IPs over wg0
T+~220s  HeartbeatSender posts cluster_peers
T+~230s  /drift shows both replicas green
```

Live tail:

```bash
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'curl -sS "http://10.80.1.1:9428/select/logsql/tail" \
    --data-urlencode "query=my_project AND _time:1m"'
```

If the swap doesn't complete within the grace window:
- `fusebox-ctl ssh <vm> "curl -sS http://127.0.0.1:4000/health"` — does the app respond?
- Inspect `ReplicaState.last_swap_error` — common values: `:timeout`, `{:rpc, :nodedown}`, `:artifact_not_on_disk`.
- If `:timeout` and boot is genuinely slow, increase `ProjectIntent.health_check_grace_seconds`.

---

## Phase 7 — Verification

All eight checks must pass.

```bash
# 1. Both VMs running
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h 'fusebox-ctl list | grep my-project'
done
# Expected: one running VM per host

# 2. No cluster_tap on br-<slug> (because there is no br-<slug> — tenant
#    projects post-2026-05-23 don't have a per-project bridge)
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h 'ip -br link | grep -E "^br-|^vx-" | grep -v fc-bridge'
done
# Expected: no br-my-project / vx-my-project anywhere

# 3. /health returns 200
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    'fusebox-ctl ssh $(fusebox-ctl list | awk "/my-project/ {print \$1; exit}") \
       "curl -sS --max-time 3 http://127.0.0.1:4000/health"'
done

# 4. ReplicaState.cluster_peers populated (proves HeartbeatSender + cluster work)
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'fusebox-ctl ssh ops-center-current
   "export HOME=/root; set -a; . /etc/app.env; set +a
    /opt/app/bin/ops_center remote -e \"
require Ash.Query
{:ok, p} = OpsCenter.Domain.Project.by_slug(\\\"my_project\\\", authorize?: false)
{:ok, rs} = OpsCenter.Domain.ReplicaState
  |> Ash.Query.filter(project_id == ^p.id)
  |> Ash.read(authorize?: false)
IO.inspect(Enum.map(rs, fn r -> {r.health, r.swap_phase, r.cluster_peers} end))
\""'
# Expected: [{:ok, :idle, [<peer>]}, {:ok, :idle, [<peer>]}] — non-empty peers on both

# 5. HAProxy serves the domain
curl -sI https://myproject.example.com/ | head -3
# Expected: HTTP/2 200 (or your app's home-page status)

# 6. Logs flowing to VictoriaLogs
ssh -i ~/.ssh/id_ed25519 -p 22 root@203.0.113.11 \
  'curl -sS "http://10.80.1.1:9428/select/logsql/query" \
    --data-urlencode "query=app_name:my_project _time:5m" --data-urlencode "limit=3"'
# Expected: at least one app log line

# 7. No stale taps for the project
for h in 203.0.113.11 203.0.113.12; do
  ssh -i ~/.ssh/id_ed25519 -p 22 root@$h \
    'echo "$(hostname): $(ip -br link | grep -c "t-my-project") project-tap(s)"'
done
# Expected: 1 each

# 8. /drift dashboard
# https://ops-center.example.com/drift — both replicas green
```

**Done when:** all eight pass.

---

## Failure recovery

For known failure modes from incident history, the answers live in:
- `infrastructure/runbooks/troubleshooting.md`
- `infrastructure/runbooks/build-and-deploy.md`
- `infrastructure/runbooks/build-agent-rebuild.md`

The 2026-05-12 + 2026-05-18 incidents shaped many of the contracts in this file. The full blameless write-ups (`2026-05-12-cluster-silent-drop`, `2026-05-18-lnzme-503s`) are kept in the operator's mgmt fork, not shipped in this repo. They capture the *why* behind each rule; ask there if you hit something unfamiliar.

---

## Maintenance: when this file should change

Update this playbook entry when:
- A new manifest §5.1 item lands that affects the onboarding contract.
- `ops_center_runtime` gains a feature that changes what a project must include.
- A new failure mode produces a new rule.

Do NOT update this entry for:
- Per-project decisions (those live in the project's own README).
- Incident write-ups (those live in `infrastructure/incidents/` or `docs/`).
- One-off recovery procedures (those become Ansible playbooks first; the playbook is what gets documented).

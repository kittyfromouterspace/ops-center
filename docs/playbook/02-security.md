# 02 — Security Baseline

Security is a property of the *whole system*, not a feature. These are the contracts that keep it that way. Most of them follow from the manifest's principles (least privilege, single source of truth, declarative state); a few are scar tissue from specific incidents.

If you are about to relax any of these to "make it work," see [01-hard-rules.md](01-hard-rules.md) R1, R2 — fix the automation instead.

---

## Threat model (what we defend against)

| Threat | Defended by |
|---|---|
| Public internet → app | TLS (Let's Encrypt), HAProxy edge filtering, nftables INPUT default-drop |
| Public internet → admin surfaces | Routes scoped to authenticated `:admin` only; no public `/dashboard` etc. |
| Compromised tenant VM → other tenants | Per-VM tap on `fc-bridge`, no cross-VM L2; nftables FORWARD per-bridge ACLs |
| Compromised tenant VM → host | nftables guest→host policy (S4) — but see the Fusebox trust-model note in S2: compromise of the *Fusebox daemon itself* is host-root (B-1461) |
| Compromised CI → prod | No CI access. Builds run on Build VM owned by us. Deploy keys are read-only per project |
| Leaked secret in commit | `mix_audit`, `sobelow`, secret-scanning hooks, encrypted-at-rest secrets |
| Unauthorized process on host (H1) | Falco eBPF syscall rules + PeriodicScanner process whitelist (`host_allowed_binaries`) |
| Critical file tampering (H2) | Falco `open_write` on `/etc`, `/opt` + PeriodicScanner FIM (SHA-256 baseline in Mnesia) |
| Privilege escalation on host (H3) | Falco `setuid`/`cap_*` syscall rules + nftables OUTPUT restrictions |
| Unexpected outbound connections (H4) | Falco `outbound_connection` + PeriodicScanner network scan (`/proc/net/tcp` parsing) |
| SSH brute-force (H5) | PeriodicScanner SSH auth scan (`/var/log/auth.log` offset tracking in Mnesia) + `SshBruteForce` alert |
| Kernel module loading (H6) | Falco `proc_access` kernel module rules |
| Crypto miner / eBPF abuse (H7) | Falco anomaly rules (CPU+network pattern, eBPF program load) |
| Config drift from declared state (H8) | PeriodicScanner config drift scan (on-disk files vs Ansible-declared reference) |
| Falco itself goes silent | `FalcoSilent` alert rule (S8) — PeriodicScanner provides defense-in-depth |
| Agent MCP query → write / cross-tenant read / secret read | Per-project `<slug>_ro` role (SELECT-only, table denylist, `default_transaction_read_only`, member of nothing) + read-only transaction + `agent_query_enabled` allow-list (ops_center DB never enabled) — manifest §2.11/§3.7, `docs/project-db-query.md` |

What we **don't** defend against (out of scope, document if you add it):

- Nation-state physical access to the hosting provider DCs.
- Compromise of the maintainer's laptop with `~/.ssh/id_ed25519`.
- Side-channel attacks on shared CPU.

---

## S1. Secrets handling — bundle by default, disk only for non-sensitive identifiers

OpsCenter has two paths for getting values into a running VM. The choice is **security-significant**, not aesthetic.

### S1.1 The two paths

**Path A — `/etc/firecracker/<slug>.env` (on-disk env file).**

- Written by `EnvBuilder` on the host. Sourced by the VM's init script before the BEAM starts.
- Permissions `0600`, owner `root:fusebox`. Tenant VMs cannot read another tenant's env file.
- Plaintext on the host disk. Survives reboots. Recoverable from a host snapshot.

**Path B — `OpsCenter.Runtime.Secrets` boot-token bundle.**

- The host writes only a *single-use boot token* to `/run/ops/boot-token` (mode 0600).
- At VM boot, the BEAM POSTs `<OPS_CENTER_URL>/api/internal/secrets/bundle` with the token, gets back a sealed bundle, applies it via `System.put_env/2`, and caches it in `:persistent_term`.
- **Plaintext never touches the VM's disk.** `/etc/firecracker/<slug>.env` does NOT contain the bundled values for that project.
- Re-readable via `OpsCenter.Runtime.Secrets.refresh!/0` for hot-rotation flows; the token's validity is governed by `OpsCenter.ControlPlane.TokenLifecycle`.
- The activation switch is implicit: presence of `OPS_CENTER_URL` (or `/run/ops/endpoint`) opts in. Absent both, OpsCenter.Runtime silently no-ops and the app falls back to Path A.

### S1.2 The principle: "no API keys, no secrets on disk"

Treat any value as belonging in the **bundle (Path B)** if it satisfies any of:

- It would let an attacker impersonate the project to a third party (API tokens, OAuth secrets, signing keys, deploy keys).
- It would let an attacker read user data (DB passwords, S3 keys, KMS credentials).
- It would let an attacker sign cookies / forge sessions (`SECRET_KEY_BASE`, `TOKEN_SIGNING_SECRET`).
- Its rotation requires re-encrypting historical material at rest (`CLOAK_KEY` — *but* `CLOAK_KEY` is a chicken-and-egg case; see §S1.4).
- It would appear in a compliance audit as a "credential" rather than "configuration."

Treat a value as belonging on **disk (Path A)** only if:

- It's a non-sensitive identifier (`SERVER_NAME`, `PHX_HOST`, `RELEASE_NODE`, `CLUSTER_NODES`).
- It's an internal network address (`DATABASE_URL` host:port portion, `VICTORIALOGS_URL`, `BUILD_AGENT_URL`).
- It's a hash for reconciliation (`ARTIFACT_HASH`, `CONFIG_HASH`).
- It's a runtime knob the operator may need to read out of band (`PORT`, `RECONCILER_MODE`).

If you're unsure, default to the bundle. The bundle is harder to extract from a compromised host.

### S1.3 What currently lives where (audit target)

This boundary is **not yet fully enforced**. As of 2026-05-24, several values are on disk that should be in the bundle:

- `DATABASE_URL` — contains the DB password as a URL-encoded query.
- `SECRET_KEY_BASE`, `TOKEN_SIGNING_SECRET`, `UPGRADE_AUTH_TOKEN`, `INTERNAL_API_TOKEN`, `CLOAK_KEY`.
- Per-project API tokens (`GITHUB_CLIENT_SECRET`, `POSTMARK_SERVER_TOKEN`, `DISCORD_WEBHOOK_URL`, etc.).

The migration target: every value above moves to the bundle; `/etc/firecracker/<slug>.env` carries only the safe-on-disk values from S1.2. Tracked as a backlog item — see [B-024](../backlog/B-024-secrets-to-bundle-migration.md).

### S1.4 Bootstrap chicken-and-egg

A few values cannot live in the bundle by construction because the bundle-fetch path needs them to find OpsCenter:

- `OPS_CENTER_URL` — required to know where to fetch from.
- `HEARTBEAT_TOKEN` — the one-time boot token. Goes to `/run/ops/boot-token` (not the env file), 0600, owned by the VM's root.
- `RELEASE_COOKIE` — required before BEAM dist starts, which is required for clustering.

These are written by Fusebox at VM start (not by EnvBuilder), into `/run/ops/` (tmpfs, gone on reboot). They're as close to "disk-free" as we can get without making the bootstrap loop unbootable.

### S1.5 Source of truth

`OpsCenter.Domain.Secret` (Cloak AES-256-GCM). Vault keys live in `infrastructure/group_vars/vault.yml` and are sourced into Ansible at deploy time.

### S1.6 Rules

- Plaintext secret material NEVER appears in:
  - Logs (`Logger.info` / `IO.puts`)
  - Commit messages, PR bodies, runbooks
  - `ReconcilerDecision.reason` field
  - The `metadata` map of Ash resources
  - This agent's memory files (`~/.claude/.../memory/`)
- `ConfigHash` fingerprints secrets by their sha256 value, never their plaintext.
- A `ContainerBinding` row chooses Path A or Path B via a `via:` field (planned in B-024). Until that ships, the binding writes Path A; bundle-eligible values are migrated per-project.

### S1.7 Adding a secret

1. Generate value: `openssl rand -base64 24` (or equivalent).
2. Add to `infrastructure/group_vars/vault.yml` (encrypted via `infrastructure/scripts/edit-vault.sh`).
3. Reference via `OpsCenter.Domain.Secret.create`.
4. Bind to an env var via `OpsCenter.Domain.ContainerBinding`. Choose `via: :bundle` if the value matches S1.2's bundle criteria; `via: :env_file` only for the explicitly safe-on-disk identifiers.
5. The reconciler's next config-hash diff triggers `apply_config` → env regen → VM restart.

---

## S2. SSH access is scoped, audited, single-key

**Bare-metal hosts (server1 / server2):**

- Port 22 (NOT 22).
- Public-key only (`PasswordAuthentication no`).
- Single operator key: `~/.ssh/id_ed25519` on the maintainer's machine.
- `~/.ssh/ops-center` exists for legacy reasons; do not rely on it.
- `ansible_user: root`; root login by key only.

**Build VM:**

- Reachable from the bare-metal host as `172.20.1.11` (server1 fc-bridge) on port 22.
- Per-project deploy keys at `/root/.ssh/deploy_key_<slug>` with SSH config alias `github-<slug>`.
- Deploy keys are **read-only on GitHub** (do not grant write access for any project).

**Tenant VMs:**

- Reachable from the bare-metal host via `fusebox-ctl ssh <vm>` (uses an exec key).
- No direct SSH from the public internet.
- No public-internet SSH bind on VMs.

**Forbidden:**

- Adding a new SSH key without recording in `infrastructure/group_vars/all.yml` `authorized_keys` and pushing via `users` role.
- Password authentication, even temporarily.
- Sudo without NOPASSWD scoping for **human** access (`/etc/sudoers.d/fusebox` is the machine account's grant file, not a reference for narrow rules — see below).

**Fusebox trust model (B-1461, option (a) — recorded deliberately):** the
`fusebox` service user is **root-equivalent**. Its sudoers grants include
`/usr/bin/chown *` and `systemd-run --unit=fusebox-vm-* *` (any root command
under a matching unit name), broad ZFS create/destroy/snapshot/send/recv, and
loop mounts over `/tmp/fusebox-*`. Treat the Fusebox daemon as a trusted
computing base component: **compromise of the daemon is host compromise.**
The per-service restart allowlists inside the sudoers file are an operational
inventory of what the control plane's converger may drive — NOT a containment
boundary against a compromised Fusebox, and application-side allowlists must
not be justified on that theory. SEC-11 (unauthenticated guest HTTP into the
daemon's API) is what makes this definition load-bearing until B-1460 closes
it. Narrowing the grants to a validated root-owned helper is B-1461 option
(b), deliberately deferred, not assumed done.

---

## S3. Firewall: nftables, default-drop, no UFW

**Canonical role:** `infrastructure/roles/nftables/`. The `firewall` role was deleted 2026-05-21 (it installed UFW, which contradicted the post-2026-05-19 design).

**Contracts:**

- Default policy: INPUT DROP, FORWARD DROP, OUTPUT ACCEPT.
- nftables is in the `inet` family. The `bridge` family is **not** used; `br_netfilter` is blacklisted so bridged frames don't traverse iptables/nftables (`docs/network-perfect-world.md` item 1; see [Incident 2026-05-22](../incidents/2026-05-22-br-netfilter-cascade.md)).
- Per-VM forwarding rules generated from `firewall_dnat_rules` in `hosts.yml`, never hand-written.
- DNS-stub drop-in for systemd-resolved is part of the nftables role (the only piece the old `firewall` role had over nftables).
- DNAT rules for WireGuard ↔ VM mappings come from `firewall_dnat_rules` in inventory.

**Forbidden:**

- `iptables -I` / `nft add rule` on production. The rule must be in the role.
- Re-enabling UFW.
- Loading `br_netfilter` (the module is blacklisted; loading it caused the 2026-05-22 bridge outage).
- `bridge-nf-call-iptables = 1` (sysctl). Blacklist + the host-network-params role keep this at 0.

---

## S4. Per-project network isolation

Every project gets:

- A dedicated VM tap (`t-<slug>-<hex>`) on `fc-bridge`.
- A unique IP in `172.20.1.0/24` (server1) or `172.20.2.0/24` (server2), allocated by `OpsCenter.Domain.NetworkPool.resolve_ip` (hash-derived /29 pool).
- A dedicated DB user + DB (`<slug>` / `<slug>`), password from `vault_postgres_<slug>_password`.
- A dedicated env file at `/etc/firecracker/<slug>.env`.

**Per-project VXLAN (br-`<slug>` + vx-`<slug>`):** retired for tenant projects 2026-05-23. Cross-server BEAM distribution now rides `wg0` over fc-bridge subnets. Only `br-ops-center` remains while ops_center awaits a small EnvBuilder special-case (manifest §5.1 #29).

**Forbidden:**

- Sharing a DB user between projects.
- A project reading another project's env file. The `fusebox` user has read-only access to `/etc/firecracker/`; tenant VMs cannot read the host filesystem at all.
- Cross-tenant TCP from inside VMs. nftables FORWARD rules permit only `fc-bridge → eth0` for outbound and pinned destinations for cluster peers.

---

## S5. TLS and edge

- HAProxy terminates TLS for every public domain on both hosts.
- Let's Encrypt certificates managed by `infrastructure/roles/haproxy/` (renewal + auto-reload).
- HSTS enforced for every project (`force_ssl` in Phoenix endpoint config).
- HTTP redirects to HTTPS at the edge.

**Forbidden:**

- A public domain without TLS.
- A project that disables HSTS.
- Mixed-content fallbacks.

---

## S6. Auth surface (OpsCenter UI)

- `AshAuthentication` with password strategy.
- TOTP 2FA, backup codes, rate limiting, audit logging.
- New signups land in `status: :pending` (manual operator approval).
- No public registration endpoint that auto-grants admin.

**Forbidden:**

- Disabling 2FA "temporarily."
- Adding an unauthenticated mutation endpoint.
- Embedding a session token in a query string.

### S6.1 Internal API (`/api/internal/*`)

Two credentials are accepted (`VerifyInternalToken`): the shared bearer
(legacy; fusebox, the server3 witness, build_agent's fallback) and a
subject-bound **capability grant** (B-1452). A grant is valid **only on
the routes made for it** (`OpsCenterWeb.Plugs.GrantRouteScope`, B-3266).
The policy is default-deny: a new route accepts the shared bearer only
until it is added to `GrantRouteScope.policy/1`, together with
`grant_route_scope_test.exs`'s expected table. A route that lets a
project read or write its own data binds the request's project to the
grant's (`{:runtime_project, param}`). Never let a tenant grant through on
a host, build or fleet-wide route.

The shared bearer is left out of every `CAPABILITY_GRANTS=enabled`
project's env (B-3266), except ops_center's own, which verifies callers
with it. `"INTERNAL_API_TOKEN_ENV" => "keep"` opts a project back in.
ConfigHash still hashes the omitted value (`EnvBuilder.hash_stand_ins/1`),
so the removal forces no restart: each project drops the token on its next
deploy. A rotation of the shared bearer still restarts those projects.
Removing the key does not revoke copies already delivered, so rotate the
bearer only after every project has redeployed.

---

## S7. CSP / Phoenix endpoint hardening

Every project's Phoenix endpoint must set, in `config/prod.exs`:

- `force_ssl: [hsts: true, max_age: 31_536_000]`
- `check_origin: ["https://<host>"]`
- `secret_key_base` from `SECRET_KEY_BASE` env var
- Static asset manifest configured (`cache_static_manifest: "priv/static/cache_manifest.json"`)

CSP headers are project-specific; default to `default-src 'self'`. If you need `unsafe-inline`, document why in `config/prod.exs`.

---

## S8. Dependency hygiene

The goal is to **run the latest stable version of every dependency** unless there's a concrete reason not to. Latest = freshest CVE fixes, freshest performance work, freshest upstream support if we have to file an issue.

### S8.1 Pre-commit defenses (passive)

- `mix_audit` — CVEs in deps. Block on findings; bump.
- `sobelow` — Phoenix security linter. Block on findings.
- `deps_unlock` — flags abandoned deps (no commits in N months).

These catch what's already broken. They don't catch "we're sitting on a six-month-old version because we forgot to upgrade."

### S8.2 Active upgrade cadence

A monthly upgrade pass, walked through systematically:

1. **List candidates.** `mix hex.outdated` returns every dep with a newer version available. `mix deps.unlock --all` then `mix deps.get` shows what would resolve if we let everything float.
2. **Read changelogs.** For every candidate at a non-trivial gap (multiple minor versions or any major version), read the upstream `CHANGELOG.md` / GitHub releases page. Note breaking changes, deprecations, security fixes.
3. **Don't be limited by `~> "1.2.0"`.** If the changelog shows a 1.3 / 1.4 / 2.0 is stable and safe, **widen the constraint** in `mix.exs` rather than leaving the dep pinned. A version constraint is a snapshot of "what we knew when we last looked"; the upgrade pass is when we look again.
4. **Bump in batches that share a theme.** Phoenix + LiveView + ecto_phoenix together. Ash + ash_postgres + ash_authentication together. Don't bundle unrelated bumps — when something regresses, the bisect is easier with thematic batches.
5. **Run the full test suite + dev sanity check + a staging deploy** before pushing to main. If any test changes behavior, capture the changelog entry that explains why in the commit message.
6. **Pin the new version.** Update `mix.exs` constraints to the new floor; let patch versions float (`~> "1.4.0"` permits `1.4.x`, blocks `1.5+`).

### S8.3 When NOT to upgrade

- A breaking change requires a migration we haven't designed. **Open a backlog item**, don't ship the bump.
- An upstream rewrite is mid-flight and the new version is marked `rc.X`. Wait for stable.
- The dep is a transitive of a top-level dep that hasn't yet picked up the bump. Pin the *top-level* dep, not the transitive.

### S8.4 Adding a new dep

- Pin to a tag or sha; floating `~>` is allowed only for known-stable libs.
- For `ops_center_runtime` (our own lib), use `github:` with a sha — see manifest §5.1 #19 for the retry-every-call lesson.
- Run the auditors locally before pushing.

### S8.5 Forbidden

- `mix deps.update --all` without reviewing the diff.
- Pinning to a branch (`branch: "main"`) — sha or tag only.
- Leaving a dep more than two minor versions behind the upstream stable release without an open backlog item explaining why.
- Skipping the changelog read because "the bump is just a minor."

Tracked as a recurring task — see [B-025](../backlog/B-025-monthly-dependency-upgrade.md).

---

## S9. Build agent supply chain

The build_agent VM is the trusted compiler for every tenant artifact. Its compromise = every artifact compromised.

**Trust boundary:**

- Build VM has read-only GitHub deploy keys per project.
- Build VM does NOT have write access to GitHub.
- Build VM does NOT have access to vault secrets (it ships artifacts; secrets are injected at deploy time by EnvBuilder on the host, not baked into the image).

**Forbidden:**

- Granting the build VM a deploy key with `pushAccess: true`.
- Baking secrets into the artifact tarball.
- Letting `mix release` see prod secrets (it shouldn't need them; `runtime.exs` reads env at boot).

---

## S10. Public surface inventory

The full inventory of what's exposed to the public internet:

| Surface | Listener | Defended by |
|---|---|---|
| 80/tcp (HTTP → HTTPS redirect) | HAProxy on both hosts | HSTS, redirect-only |
| 443/tcp (HTTPS) | HAProxy on both hosts | TLS, per-domain ACLs, app auth |
| 22/tcp (SSH) | sshd on both hosts | key-only, fail2ban (via `nftables` role), no password |
| 51820/udp (WireGuard) | wg0 on both hosts | per-peer keys, no anonymous handshake |

Anything else listening publicly = bug. `nftables` INPUT default-drop catches stray binds; the alert (`AllReplicasDown`-class rules) catches policy regressions.

---

## S11. Logging and telemetry hygiene

- All app logs go to **VictoriaLogs** at `http://172.20.0.1:9428` (DNAT'd to `wireguard_ip:9428`).
- Structured JSON (`logger_json`) is required so VL can parse.
- No `IO.puts` in production code.
- Telemetry events carry `:emitted_at` (wall clock); clock skew > 30s is a notify-tier event (see manifest §5.3 + alert-driven-monitoring-proposal §11.5).

**Forbidden:**

- Logging secret material (see S1).
- Logging full request bodies for routes that accept secrets (auth, password reset).
- A new telemetry event without a documented consumer (manifest §1.4 — every fact has a writer; corollary: every event has a reader).

---

## S12. Incident response

When a real security incident occurs:

1. **Rotate.** Any leaked credential rotates immediately, even before root cause is known.
2. **Document.** New file `docs/security-incident-YYYY-MM-DD-<slug>.md` with timeline, scope, blast radius, remediation, follow-ups.
3. **Reconcile with the manifest.** If the incident fits an existing §5.1 item, link it. If not, propose a new item.
4. **Add detection.** Either a new alert rule (with runbook) or an explicit "we accept this gap because…" in the post-mortem.

The 2026-05-03, 2026-05-11, 2026-05-12, 2026-05-18, 2026-05-22 incidents are the reference cadence. Each produced manifest amendments, runbook updates, and tests.

---

## What's NOT covered here

- Per-route authz design (lives in `lib/ops_center_web/router.ex` + the resource policies).
- Phoenix-level rate limiting beyond auth (project-specific, not standardised).
- DDoS at the edge (the hosting provider-provided, out of scope).

If you discover a gap in this baseline that's not already in manifest §5.1, add it via the manifest amendment process. Don't patch silently.

---

## S13. Host-level security monitoring (added 2026-05-26)

Full design: `docs/host-security-monitoring.md`. This section captures the security-relevant contracts.

### S13.1 Detection layers

Two complementary layers, neither sufficient alone:

| Layer | Writer | Frequency | Gap coverage |
|---|---|---|---|
| Falco (eBPF) | Syscall tracer | Real-time | Catches ephemeral processes that start+exit between PeriodicScanner ticks |
| PeriodicScanner | `/proc` + file reads | 60s tick | Catches what Falco misses if Falco is down; persists state in Mnesia for forensic history |

### S13.2 Writer attribution

- Falco owns real-time syscall events (`source: :falco`). It does NOT read `/proc` or hash files.
- PeriodicScanner owns periodic host state snapshots (`source ∈ {:process_scan, :network_scan, :fim, :ssh_auth, :config_drift}`). It does NOT trace syscalls.
- No overlap. Both feed the same `POST /api/internal/security/events` pipeline.

### S13.3 Whitelist single-source

`host_allowed_binaries` is defined once as an Ansible variable in `infrastructure/group_vars/all.yml`. Ansible renders it to:
1. Falco custom rules (`/etc/falco/rules.d/firecracker-host.yaml`)
2. Fusebox process whitelist (`/etc/fusebox/security/process_whitelist.json`)

To add an allowed binary, change the Ansible variable and re-run the playbook. Do not edit either rendered file directly.

### S13.4 Mnesia persistent state

Mnesia stores: FIM baselines, SSH auth log offsets, security event history, artifact inventory. `disc_copies` survives host reboots. Replicates across both Fusebox nodes via BEAM distribution. Operational concerns (deploy reconnection, schema migration) documented in `docs/host-security-monitoring.md` §10.

### S13.5 CRITICAL event dispatch

Security events with `severity: :critical` bypass the normal 1-minute `MonitoringTick` and dispatch out-of-band via `AlertManager.submit_findings/1` (same pattern as `ReconcilerWatchdog`). Target: sub-second page delivery for host compromise indicators.

### S13.6 Forbidden

- Running `nft list ruleset` or any shell command from PeriodicScanner. Read files via `File.read/1` only.
- Inspecting packets from Falco. Detection-only, no blocking actions.
- Bypassing the single-source whitelist. One Ansible variable, rendered to both consumers.
- Alerting on a single unexpected process if it exits within one PeriodicScanner tick (Falco handles ephemeral processes).

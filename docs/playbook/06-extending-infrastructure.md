# 06 — Extending the Infrastructure

How to add new infrastructure pieces (a service, a sysctl, a firewall rule, a host-level process, a new Ansible role) without violating the principles in [00-principles.md](00-principles.md) or the rules in [01-hard-rules.md](01-hard-rules.md).

If you're adding a new *project*, this is the wrong file — see [07-adding-projects.md](07-adding-projects.md).

---

## The pattern for any infra change

Every change goes through five steps. Skipping a step is a regression.

```
┌──────────────────────────────────────────────────────────────────────┐
│ 1. Role           Declarative state in infrastructure/roles/<role>/  │
│ 2. Playbook       Composition in infrastructure/playbooks/*.yml      │
│ 3. Inventory      Per-host config in infrastructure/inventories/.../ │
│ 4. Runbook        Operator surface in infrastructure/runbooks/*.md   │
│ 5. Tests          Smoke-check the change reapplies cleanly           │
└──────────────────────────────────────────────────────────────────────┘
```

Every box must be ticked before the change ships.

---

## Step 1 — Role

A role is the smallest reproducible unit of infrastructure. Layout:

```
infrastructure/roles/<name>/
├── defaults/main.yml       # default vars (overridable)
├── files/                  # static files copied as-is
├── handlers/main.yml       # restart/reload triggers
├── tasks/main.yml          # the imperative side
├── templates/*.j2          # jinja2 templates with vars
└── README.md               # what this role does, what it owns, when to use
```

**Contract:**

- **Idempotent.** Running the role twice produces the same state.
- **Narrow.** One role = one component. Don't combine "firewall" with "DNS".
- **No host-specific logic.** Per-host differences come from inventory vars, not from `when: inventory_hostname == "server1"`.
- **Templates use the role's vars.** Don't reference vars from another role unless declared as a dependency.
- **Handlers, not blind restarts.** A change to `nftables.conf.j2` triggers `reload nftables` via `notify:`, NOT a `command: systemctl restart nftables` at the end of tasks.

**Reference role:** `infrastructure/roles/nftables/`. Read it before writing a new one.

---

## Step 2 — Playbook

Playbooks compose roles. They live in `infrastructure/playbooks/`.

**Three kinds:**

| Kind | Examples | When |
|---|---|---|
| **Reconciliation** | `site.yml`, `harden.yml`, `rebuild-server.yml` | Idempotent full-host apply |
| **Targeted** | `harden-network.yml`, `apply-fusebox-role.yml`, `setup-cluster-networks.yml` | Apply one role or a small set |
| **Recovery** | `rebuild-build-vm.yml`, `recover-vm-taps.yml`, `restore-bridges.yml` | One-shot fix for a known failure mode |

**Contract:**

- Every new role MUST be included in `site.yml` (the canonical full-host apply).
- Targeted playbooks exist for fast iteration during development; they are not a substitute for `site.yml`.
- Recovery playbooks are the **codified version** of a manual fix. Once you've handled a failure twice, write the playbook.
- All playbooks default to `become: true` only if root is required; prefer `become: false` and elevate per-task.

**`site.yml` ordering** (matters):

1. `common` — base packages, time sync, ssh.
2. `users` — SSH keys, sudoers.
3. `host-network-params` — sysctl + bridge module load (split out of nftables 2026-05-23).
4. `nftables` — firewall + DNS-stub drop-in.
5. `wireguard` — wg0 mesh.
6. `firecracker` — host-side Firecracker bits + fc-bridge.
7. `postgres` / `pgbouncer` / `patroni` — DB stack.
8. `haproxy` — public edge.
9. `victoria_logs` — log ingest.
10. `fusebox` — host daemon (depends on everything above).
11. Per-project roles, in order: `build_container` (server1 only) → tenant project bootstraps.

**Adding a new role:** insert it where dependencies dictate. If the role has no dependencies, append it. Don't reorder without a documented reason.

---

## Step 3 — Inventory

Per-host config lives in:

- `<inventory>/group_vars/all.yml` — defaults for all hosts.
- `<inventory>/group_vars/<group>.yml` — defaults for a group (e.g., `compute.yml`).
- `<inventory>/hosts.yml` — per-host overrides.
- `<inventory>/group_vars/vault.yml` — encrypted secrets.

`<inventory>` is your inventory directory in the private mgmt fork. A playbook
that loads a vars file by name uses
`{{ ops_vars_dir | default(inventory_dir ~ '/group_vars') }}/<file>.yml`;
never `playbook_dir`-relative paths into this repository.

**Contract:**

- Vars used by multiple roles live in `all.yml`. Vars used by one role live in `defaults/main.yml` of that role.
- Secrets ALWAYS in `vault.yml`, never in `all.yml`.
- Per-host overrides in `hosts.yml`, never via Ansible facts (`ansible_host` is the exception).
- Editing the vault: `infrastructure/scripts/edit-vault.sh`.

**Forbidden:**

- A secret in plain text outside the vault.
- A per-host variable inferred from `inventory_hostname` inside a template (use inventory vars).
- A var that exists in both `all.yml` and `hosts.yml` without an explicit reason.

---

## Step 4 — Runbook

A runbook is the operator's interface to the role. If a role exists without a runbook, the operator has no way to act when something goes wrong.

**Required structure** (enforced by `mix opscenter.lint_runbooks`):

1. **Symptom** — one line, matches what the operator will see.
2. **Likely Causes** — ordered by frequency.
3. **Diagnostic Commands** — copy-pasteable. Prefer `fusebox-ctl` over raw `ssh`.
4. **Remediation** — least destructive first.
5. **Escalation** — who/what when remediation fails.

**Where runbooks go:**

- `infrastructure/runbooks/<topic>.md` — one per topic (not one per role).
- The proposal's "no alert without a runbook" rule covers alert rules; the same applies to operational components: no role without a runbook entry.

**Existing runbooks** (the ones that exist today are the reference):

- `vm-management.md` — SSH access, VM listing/starting/stopping, common IPs
- `build-and-deploy.md` — manual build/deploy steps, verification, rollback
- `database-backups.md` — backup status, restore from local/Tarsnap
- `host-services.md` — HAProxy, PostgreSQL/Patroni, WireGuard, firewall, VictoriaLogs, Fusebox
- `troubleshooting.md` — app not starting, DB connectivity, SSH failures, cluster issues
- `build-agent-rebuild.md` — rootfs+sidecar split recovery (2026-05-23)

---

## Step 5 — Tests

You don't need full integration tests for every infra change. You do need:

**Smoke tests:**

- `ansible-playbook --check` (dry run) — does the role parse and converge?
- Apply on one host (`--limit server1`), verify expected state, apply on the other.
- Re-apply on the same host. Second run should be `changed=0`.

**Required state checks** (after applying):

- The service / file / sysctl / interface exists.
- The handler fired (if expected).
- No unrelated services restarted.

**For high-blast-radius roles** (firewall, networkd, fusebox):

- Pre-flight: verify health of all VMs.
- Apply.
- Post-flight: verify health of all VMs.
- If anything moved, capture state for the runbook.

**Forbidden:**

- Shipping a role with no smoke test.
- Skipping the re-apply check ("it changed=0 once, that's enough").

---

## Secret handling — Ansible vault vs OpsCenter secret store

When you introduce a new secret while extending the infrastructure, you have to decide **which store owns it**. There are exactly two legitimate stores and they sit at different layers of the dependency stack. Pick one. Picking both is a [§4 invariant 1](../manifest.md#4-invariants) violation (two writers for the same fact).

This section is the layer ABOVE [02-security.md §S1](02-security.md#s1-secrets-handling--bundle-by-default-disk-only-for-non-sensitive-identifiers). S1 governs the on-disk-env-file-vs-bundle choice *inside* the OpsCenter path. This section governs whether the secret enters the OpsCenter path at all.

### The two stores

| Store | Backing | What it's for |
|---|---|---|
| Ansible vault | `<inventory>/group_vars/vault.yml` (encrypted via `ansible-vault`) | Secrets the **host** needs before OpsCenter exists, or to provision/bootstrap OpsCenter itself. |
| OpsCenter Secret store | `OpsCenter.Domain.Secret` (Cloak AES-256-GCM at rest) bound to env vars via `OpsCenter.Domain.ContainerBinding` | Secrets a **tenant VM (or OpsCenter itself)** reads at runtime. |

**Vault examples (host-scoped, pre-OpsCenter):**

- Patroni's superuser password — consumed by `infrastructure/roles/postgresql/` during cluster bootstrap, well before OpsCenter is reachable.
- WireGuard peer keys — consumed by `infrastructure/roles/wireguard/`; the mesh has to come up before any VM can talk to OpsCenter.
- The seed material OpsCenter uses to sign its first boot token (`CLOAK_KEY` seed for the very first deploy). Once OpsCenter is up, its own secret store owns it.
- SSH host keys baked into images by `infrastructure/roles/firecracker_image/`.
- `vault_postgres_<slug>_password` — consumed by `infrastructure/roles/postgresql/` to *create* the DB + role for a tenant. The same value also lives in OpsCenter as a `Secret` so `EnvBuilder` can compose `DATABASE_URL`. This is the one place we tolerate duplication; see "DB password carve-out" below.

**OpsCenter Secret store examples (runtime, post-OpsCenter):**

- `SECRET_KEY_BASE`, `TOKEN_SIGNING_SECRET`, `UPGRADE_AUTH_TOKEN`, `INTERNAL_API_TOKEN`, `HEARTBEAT_TOKEN`.
- Per-project API tokens consumed by the application: `GITHUB_CLIENT_SECRET`, `POSTMARK_SERVER_TOKEN`, `DISCORD_WEBHOOK_URL`, third-party webhook signing keys.
- Anything the tenant Phoenix endpoint reads from `System.fetch_env!/1` in its `runtime.exs`.

### Decision rule

> **Prefer the OpsCenter Secret store. The vault is the exception, only when the consumer needs the secret without OpsCenter being reachable.**

Concretely, ask: *is there a path where the consumer of this secret runs while OpsCenter is down, missing, or not yet provisioned?* If yes → vault. If no → OpsCenter.

For the OpsCenter-path values, [Playbook S1](02-security.md#s1-secrets-handling--bundle-by-default-disk-only-for-non-sensitive-identifiers) takes over to choose between `via: :env_file` (non-sensitive identifier on disk) and `via: :bundle` (sensitive material, BEAM-only, never on disk). The `via: :bundle` mechanism becomes the default for high-sensitivity values once [B-024](../backlog/B-024-secrets-to-bundle-migration.md) ships. Until then, all `ContainerBinding`s land in the env file and the principle is the same: store, then choose the delivery path inside the store.

### Don't double-store

If a value can live in OpsCenter, **remove it from the vault**. Two writers for the same secret means:

- Rotation can drift (you rotate in OpsCenter; the vault copy goes stale; some role re-templates the stale copy onto the host the next time Ansible runs).
- Audit becomes ambiguous (which copy was used at deploy time?).
- The §4 invariant 1 contract no longer holds.

Migration shape: **migrate-and-remove, never migrate-and-leave-stale.**

1. Create the `OpsCenter.Domain.Secret` + `ContainerBinding`.
2. Verify the consumer reads the value via env (`/etc/firecracker/<slug>.env` or the bundle) on the next deploy.
3. Open `infrastructure/scripts/edit-vault.sh`, delete the `vault_<name>` key, save, commit.
4. Re-run the affected role with `--check`; nothing should change. If the role still templates the vault value somewhere, that's the bug — fix the role to stop referencing it.

### How to add each kind

**Vault path** (host-scoped, pre-OpsCenter):

```bash
# Generate
openssl rand -base64 24

# Add to vault
infrastructure/scripts/edit-vault.sh
# vault_<scope>_<name>: "<value>"

# Reference in the role:
#   templates/foo.conf.j2     -> {{ vault_<scope>_<name> }}
#   tasks/main.yml            -> ansible_vault var, never logged

# Vault values MUST NOT be templated into a tenant VM's env file.
# Tenant VMs read from OpsCenter's store, not from Ansible inventory.
```

Concrete vault touchpoints today: `infrastructure/roles/postgresql/`, `infrastructure/roles/wireguard/`, `infrastructure/roles/firecracker_image/`.

**OpsCenter path** (runtime, post-OpsCenter):

```elixir
# Create the secret
{:ok, s} = OpsCenter.Domain.Secret
|> Ash.Changeset.for_create(:create,
     %{name: "my_project/SECRET_KEY_BASE", value: "<value>"},
     authorize?: false)
|> Ash.create(authorize?: false)

# Bind to an env var. Choose via: per S1.2:
#   - :env_file for non-sensitive identifiers (PHX_HOST, CLUSTER_NODES, ...)
#   - :bundle   for credentials, once B-024 ships
#                (today, all bindings land in env_file — the principle stands)
OpsCenter.Domain.ContainerBinding
|> Ash.Changeset.for_create(:create,
     %{project_slug: "my_project",
       env_var_name: "SECRET_KEY_BASE",
       secret_id: s.id
       # via: :bundle    # once B-024 ships
     },
     authorize?: false)
|> Ash.create(authorize?: false)
```

The reconciler's next config-hash diff dispatches `apply_config`, the env file is regenerated (and, once B-024 ships, the bundle map is rebuilt), and the VM picks up the value on its next swap.

### DB password carve-out

The one tolerated duplication: `vault_postgres_<slug>_password` lives in **both** stores.

- Vault copy is consumed by `infrastructure/roles/postgresql/` to create the role + grant the DB (Ansible has to run before OpsCenter knows the project exists).
- OpsCenter copy is consumed by `EnvBuilder` to compose `DATABASE_URL` for the tenant VM at deploy time.

This is *acceptable* because the Ansible-side use is a one-shot at provisioning (idempotent role; the role re-applying with the same vault value is a no-op). It is *not* an excuse for a second store. New secrets do not get this carve-out without an explicit reason documented in the role's README.

### Forbidden

- Plaintext secrets in `<inventory>/group_vars/all.yml`, `<inventory>/hosts.yml`, project repos, commit messages, runbooks, PR descriptions, or this agent's memory files.
- The same secret in both vault and OpsCenter (except the DB-password carve-out above) — pick one writer, delete the other.
- Adding a third store ("just this once we'll write it to `/etc/foo/secret.conf` via Ansible because the role needs it at runtime"). If a host service genuinely needs a runtime secret post-OpsCenter, the answer is to teach it to read from OpsCenter (via the same bundle endpoint Fusebox already calls), not to invent a new on-disk file.
- Templating a vault value into a tenant VM's env file. The vault is **host-scoped**; tenant VMs are downstream of OpsCenter and read from OpsCenter's store.
- Leaving a vault entry behind after migrating its value to OpsCenter. Migrate-and-remove.

**Done when:** for every new secret introduced by the change, exactly one store owns it; the decision rule above clearly points to that store; any vault entry made obsolete by the change is deleted in the same PR.

---

## Naming conventions

| Resource | Convention | Example |
|---|---|---|
| Role | `lowercase_with_underscores` | `nftables`, `host_network_params`, `fusebox` |
| Playbook | `verb-noun.yml` | `harden-network.yml`, `setup-cluster-networks.yml`, `rebuild-build-vm.yml` |
| Runbook | `topic-name.md` (kebab) | `host-services.md`, `build-agent-rebuild.md` |
| Inventory var | `lowercase_snake` | `fc_bridge_ip`, `wireguard_ip`, `firewall_dnat_rules` |
| Vault var | `vault_<scope>_<name>` | `vault_postgres_blog_password`, `vault_postmark_server_token` |
| Bridge | `br-<slug>` (kebab) | `br-ops-center`, `fc-bridge` |
| Tap | `t-<slug>-<hex>` (VM), `c-<slug>-<hex>` (cluster, legacy) | `t-blog-32c7205f50b7` |

---

## When a change crosses repos

OpsCenter ships changes to the build_agent / fusebox repos when those changes implement work documented in `docs/manifest.md` §5.1.

**Procedure:**

1. Implement in the sibling repo (`/home/operator/code/build_agent/` or `/home/operator/code/fusebox/`).
2. Commit with a message that references the manifest item (`fix(watchdog): only attach br-ops-center when env has CLUSTER_IP` etc.).
3. Push.
4. OpsCenter's reconciler picks up the new sha automatically (if the project is registered with a webhook) or via a manual `ProjectIntent.desired_source_ref` update.
5. After the sibling is deployed, update the manifest §5.1 item to reflect "done."

**Forbidden:**

- A change in OpsCenter that depends on un-shipped fusebox/build_agent code.
- A cross-repo change without a manifest update.

---

## When you must touch production directly

Three exceptions (see also [01-hard-rules.md](01-hard-rules.md) R2):

1. **Reading state.** `ssh`, `journalctl`, `fusebox-ctl list`, `curl /health`, `psql` SELECTs.
2. **Operator escape hatch.** `ProjectIntent.paused = true`, `desired_version` rollback, future `/drift` per-row dispatch.
3. **Fusebox-mediated writes.** `fusebox-ctl eval "Fusebox.Env.write(...)"` — the fusebox IS the actuator for that file, so this is "going through the right channel," not bypassing it.

**Everything else** (writing files, restarting services, editing nftables) must go through Ansible. If you find yourself wanting to do it directly, you've discovered an automation gap. Fix the gap.

---

## Pre-merge checklist for infra changes

- [ ] Role exists at `infrastructure/roles/<name>/`.
- [ ] Role is idempotent (verified by re-apply showing `changed=0`).
- [ ] Role is in `site.yml` (or has documented reason for exclusion).
- [ ] Targeted playbook exists if the change is operator-runnable.
- [ ] Recovery playbook exists if the change introduces a new failure mode.
- [ ] Runbook section updated with diagnostic + remediation commands.
- [ ] Inventory vars documented in role README + `group_vars/all.yml`.
- [ ] Secrets are in `vault.yml` (not in `all.yml`).
- [ ] Secrets are in the right store per §"Secret handling" (vault for pre-OpsCenter; OpsCenter Secret for runtime-readable).
- [ ] Pre-flight + post-flight health checks documented.
- [ ] Applied to **both** servers (or has explicit per-host carve-out).
- [ ] If cross-repo: manifest §5.1 updated.

If a box is unchecked, the change is incomplete. Don't merge.

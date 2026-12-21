# Build Agent Operations

The build agent is a first-class architectural component (manifest §2.2) with three runtime properties that distinguish it from a regular project:

1. **Rootfs** = prebaked Alpine + asdf base + content-addressed release tarball injected on top (mirrors any other project).
2. **Build cache** = sidecar persistent volume at `/var/lib/build_agent/cache/` (manifest §1.3 carve-out).
3. **Bootstrap** = one-time out-of-band procedure documented here, used at initial provisioning and after catastrophic loss of all build_agent state.

This runbook is the *only* documented place where build_agent recovery procedures live. Code comments and shell scripts do not count.

## Bootstrap (cold-start)

Run this once per install, when no builder has ever run (the `build_agent`
project has no version). Later updates go through the normal pipeline.

Before you start:

- OpsCenter runs and `playbooks/register-platform.yml` has been run.
- The release resolves: either the installation reports one (`GET /api/v1/release`,
  API key `vault_ops_center_release_api_token`) or `ops_center_release_pin` names a
  signed release tag (first install). See `roles/release_ref`.
- Your management repo holds your own copy of `release-signers`
  (see `docs/release-signing.md`).

```bash
ansible-playbook -i <inventory> playbooks/bootstrap-builder.yml \
  -e release_signers_file=/path/to/release-signers
```

On the build host, the playbook verifies the tag and compiles the builder in a
throwaway container, prepares its base image, formats the cache volume if it is
empty, and calls `OpsCenter.Release.Bootstrap.adopt_builder/1`. The reconciler
then starts the VM. An unsigned tag, or one signed with another key, stops the
run before anything is compiled.

If the builder is broken and can't build its own successor, run the same command
for a newer tag with `-e builder_replace=true`.

The first build of a project also installs its Erlang, Elixir and Node on the
cache volume, which takes several minutes.

## Cache management

The sidecar cache at `/var/lib/build_agent/cache/` holds:

- `/build/_build` — compiled project artifacts (Mix build outputs across all projects).
- `/build/.hex` — Hex package cache.
- `/build/.mix` — Mix archive cache.
- `/root/.asdf` — asdf shims and downloaded toolchains.

Clear it when:

- A bad dependency version is poisoning builds and a fresh `hex.fetch` would resolve it.
- The volume is approaching capacity (`du -sh /var/lib/build_agent/cache/`).
- After a major Erlang/Elixir version bump that invalidates compiled NIFs.

Clearing is safe; the next build will rebuild caches from upstream registries. First build after a clear takes ~10 min (Erlang compile via asdf); subsequent builds are seconds.

```bash
# Stop the build_agent VM
fusebox-ctl stop build_agent

# Clear cache (on the host)
sudo rm -rf /var/lib/build_agent/cache/*

# Restart — the reconciler will dispatch start_vm_for_version on the next tick
```

## Reboot recovery (steady state)

After a host reboot:

1. `cluster-networks.service` re-creates the fc-bridge and per-project VXLANs (Ansible-declared, manifest §1.5).
2. `fusebox.service` starts. `Fusebox.Autostart` re-adopts the build_agent VM from `recovery.json`.
3. The sidecar cache volume is auto-mounted (Ansible-declared, persists across reboots).
4. The build agent registers with OpsCenter and starts polling the queue.

No manual intervention required. If `Fusebox.Autostart` doesn't pick it up (e.g. `recovery.json` is missing because the host was wiped), the bootstrap task is the recovery path.

## Why this is a manifest §1.3 carve-out

§1.3 bans mutable refs because they break reproducibility ("which version is `latest` *actually* pointing at?"). The build_agent cache is mutable-by-design — it's a Hex/asdf cache, not a runtime artifact path. The reproducibility property is preserved because every cache entry can be regenerated deterministically from public registries. Treat anything else mutable in the system as a §1.3 violation.

## What this runbook intentionally does not cover

- **Per-project build failures.** Build agent compiles many projects; per-project compile errors belong in the affected project's runbook, not here.
- **Build queue inspection.** That's `/drift` and the OpsCenter LiveViews (manifest §2.9). This runbook covers the build_agent VM itself — the *infrastructure*, not its workload.

## See also

- [docs/manifest.md §2.2](../../docs/manifest.md) — Build agent component definition and lifecycle.
- [docs/manifest.md §1.3](../../docs/manifest.md) — Content-addressed artifacts (and the build cache carve-out).
- [docs/manifest.md §5.1 #21](../../docs/manifest.md) — Owed work for the first-class lifecycle migration.
- [docs/manifest.md §5.3](../../docs/manifest.md) — Why the bootstrap task is a first-class operator escape hatch.
- `your-org/build_agent` repo — application code.
- `infrastructure/roles/build_agent/` — Ansible role (rename in progress from `build_container`).

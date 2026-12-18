# Build Agent Operations

The build agent is a first-class architectural component (manifest §2.2) with three runtime properties that distinguish it from a regular project:

1. **Rootfs** = prebaked Alpine + asdf base + content-addressed release tarball injected on top (mirrors any other project).
2. **Build cache** = sidecar persistent volume at `/var/lib/build_agent/cache/` (manifest §1.3 carve-out).
3. **Bootstrap** = one-time out-of-band procedure documented here, used at initial provisioning and after catastrophic loss of all build_agent state.

This runbook is the *only* documented place where build_agent recovery procedures live. Code comments and shell scripts do not count.

## Bootstrap (cold-start)

Run this when there is no `BuildArtifact` row for build_agent in OpsCenter — i.e. the very first provisioning, or after catastrophic loss of all build_agent state (e.g. the 2026-05-19 network migration that left the persistent rootfs orphaned).

In steady state this procedure is never needed. If you find yourself running it more than once per cluster lifetime, that's a manifest §5.1 #21 regression — file an incident.

### Prerequisites

- A musl Alpine build environment (a developer Alpine VM, a CI runner, or `docker run -it alpine:latest`).
- Network access to server1 (SSH on port 22 as root).
- OpsCenter `INTERNAL_API_TOKEN` (in vault / on the host at `/etc/firecracker/ops_center.env`).
- `your-org/build_agent` checked out at the commit you want to bootstrap.

### Procedure

From the developer machine, with the OpsCenter repo checked out:

```bash
mix opscenter.build_agent.bootstrap <git_sha> \
    --target server1 \
    --token "$INTERNAL_API_TOKEN"
```

This will:

1. Cross-compile a musl release for build_agent at the given git_sha.
2. Inject the release into the prebaked `build_agent-prebaked.ext4` base image, producing `<artifact_hash>.ext4` locally.
3. SCP the resulting `.ext4` to `/var/lib/firecracker/images/<artifact_hash>.ext4` on the target server.
4. POST `/api/internal/artifacts` to register the hash with `status: :ready` and `present_on_servers: [target]`.
5. POST `/api/internal/build-queue/.../done` (a synthetic queue row marking the bootstrap as complete, so the standard flow continues).
6. Poll `/drift` until build_agent shows `:converged` on the target server.

Steps 4 and 5 are idempotent; the task is safe to re-run if any step fails.

Expected wall-clock: ~10 min (8 of which is Erlang/Elixir compilation; faster if the dev machine has a cached toolchain).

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

# Build Agent — Rebuild and Corruption Avoidance

Companion to [build-agent.md](build-agent.md). That document covers the
*concept* (§1.3 carve-out, bootstrap, reboot recovery). This one covers
the *operational mechanics* of the 2026-05-23 rewrite: the rootfs +
sidecar split, the corruption footgun it eliminates, and the one-shot
playbook that rebuilds the VM from scratch.

## Architecture summary

```
┌────────────────────────────────────────────────────────────┐
│ host: server1                                              │
│                                                            │
│   /var/lib/firecracker/images/build-container.ext4         │
│     IMMUTABLE rootfs (~2 GB)                                │
│     • Alpine + system packages                             │
│     • /usr/local/sbin/setup-toolchain.sh                   │
│     • /etc/init-extra.sh                                   │
│     Rebuilt from scratch in ~5 min via Podman              │
│                                                            │
│   /var/lib/build_agent/cache.ext4                          │
│     MUTABLE sidecar (~10 GB)                                │
│     • /persistent/build      (project clones, _build)      │
│     • /persistent/asdf       (Erlang/Elixir/Node toolchain)│
│     • /persistent/ssh-user   (deploy keys, .ssh/config)    │
│     • /persistent/ssh-host   (host keys → /etc/ssh)        │
│     Survives rootfs rebuilds                               │
│                                                            │
│   build-agent.service (top-level oneshot)                  │
│     ExecStart = fusebox-ctl start build-agent              │
│                   --image <rootfs>                         │
│                   --sidecar <cache>                        │
│                   --persistent                             │
│                                                            │
└────────────────────────────────────────────────────────────┘
                              │
                              ▼ Firecracker
┌────────────────────────────────────────────────────────────┐
│ VM: build-agent                                            │
│   /dev/vda → rootfs (read-write, but never modified in     │
│              practice — init only)                         │
│   /dev/vdb → sidecar (read-write, all mutable state)       │
│                                                            │
│   init mounts /dev/vdb at /persistent, then bind-mounts    │
│   subdirs into /build, /root/.asdf, /root/.ssh, /etc/ssh.  │
│   Fresh sidecar → 10 min bootstrap.                        │
│   Subsequent boots → seconds.                              │
└────────────────────────────────────────────────────────────┘
```

## The corruption footgun (do not do this)

**NEVER loop-mount the rootfs or sidecar ext4 file on the host while
the VM owns it.** That includes:

- `mount -o loop /var/lib/firecracker/images/build-container.ext4 /mnt/anything`
- `losetup /dev/loopN /var/lib/firecracker/images/build-container.ext4`
- Anything that calls `fusebox-ctl image-inject --base build-container.ext4 ...`
  with the build-agent VM running (image-inject loop-mounts the base).

Linux's loop driver does not share its cache between two mounts of the
same backing file. Writes from one mount are invisible to the other,
and whichever mount flushes last wins per block. The 2026-05-22 incident
was caused by the rootfs being loop-mounted at `/mnt/build_chroot` (an
ad-hoc chroot from May 19) while Firecracker was using the same file.
When the VM stopped six days later, the chroot's stale snapshot beat
the VM's six days of writes. Build_agent woke up to an empty rootfs.

The rebuild playbook below explicitly refuses to proceed if either
file is loop-mounted anywhere. If you hit that check, unmount the
offender (`losetup -j <path>` to find it, `umount` and `losetup -d`
to clear it) and re-run.

## Rebuild the VM

### Common case: rootfs rebuild, keep cache

```bash
cd infrastructure
ansible-playbook playbooks/rebuild-build-vm.yml
```

What this does:
1. Stops the running VM cleanly (fusebox-ctl stop --force, then
   systemctl stop).
2. Verifies neither the rootfs nor the sidecar is loop-mounted
   elsewhere.
3. Removes `/var/lib/firecracker/images/build-container.ext4`.
4. Runs the `build_container` role, which:
   - Rebuilds the rootfs via Podman (~5 min)
   - Skips the sidecar (it already exists, mkfs is idempotent)
   - Starts the VM via systemd
   - Waits for SSH
   - Pushes deploy keys + SSH config + env file
   - Calls `/etc/init-extra.sh` inside the VM to nudge the daemon start
5. Polls `http://build_vm_ip:4001/health` for up to 10 min.

Expected wall-clock: 5–7 min (rootfs build dominates). If the daemon
doesn't come up by the end, the toolchain bootstrap is still in progress
inside the VM — check `/var/log/init-extra.log` via SSH:

```bash
ssh -i /var/lib/firecracker/ssh/exec_key root@172.20.1.11 \
  tail -f /var/log/init-extra.log
```

### After cache corruption: wipe everything

```bash
ansible-playbook playbooks/rebuild-build-vm.yml -e wipe_cache=true
```

This adds: remove `/var/lib/build_agent/cache.ext4` before running the
role. The role's `mkfs.ext4` then creates a fresh sidecar; init-extra.sh
inside the VM does the full bootstrap (asdf install, Erlang compile,
project clones, build_agent build).

Expected wall-clock: ~15–20 min (Erlang compile from source dominates).

### After a host reboot

Nothing — the systemd unit is `enabled` and starts at boot. Fusebox's
`Autostart` re-adopts the VM from `recovery.json` if it was running
before the reboot. If something deeper is wrong, run the rebuild
playbook.

## Why two ext4 files and not one big rootfs

The 2026-05-22 incident showed that a persistent rootfs holding *both*
the immutable toolchain and the mutable build state is a single point
of failure. One slip (a chroot mount, an `fsck.ext4`, an interrupted
write) and you lose everything — toolchain *and* the asdf install *and*
every project clone *and* every `_build` cache.

Splitting them means:

| Failure | Old (single rootfs) | New (rootfs + sidecar) |
|---|---|---|
| Rootfs ext4 corruption | Total loss: rebuild + re-bootstrap | Rebuild rootfs in 5 min; sidecar preserved |
| Sidecar ext4 corruption | n/a | Wipe sidecar, full bootstrap (15 min) |
| Loop-mount aliasing (today's bug) | Cascading data loss | Playbook refuses to run; operator fixes the alias first |
| Toolchain upgrade | Risky in-place asdf install | Wipe sidecar, get fresh toolchain on next boot |
| Build cache poisoning | Mix into rootfs cleanup | `rm -rf /persistent/build/_build` from inside the VM |
| Operator clones a wrong-branch project | Stuck on rootfs | Fix on sidecar, no rootfs touch |

The rootfs is also faster to rebuild — Podman, declarative, ~5 min.
The original setup-toolchain-from-scratch path was ~10 min and required
the VM to be up and SSH-reachable first.

## When to update each piece

### Rootfs rebuild (run `rebuild-build-vm.yml` without `wipe_cache`)

- Alpine version bump (`firecracker_image_base`).
- New system package added to the build-tools layer.
- Init script or `/etc/init-extra.sh` changed.
- After any container-side packaging change.

### Sidecar wipe (`-e wipe_cache=true`)

- Asdf version bump (asdf install lives on the sidecar).
- Erlang / Elixir / Node version bump that you want to take effect
  cleanly (the `init-extra.sh` will install the new version on the
  next boot, but old installs accumulate).
- Sidecar ext4 corruption detected.
- "I want a clean slate" — at the cost of a 15-min full bootstrap.

### Nothing required

- A new project added to OpsCenter — its first build clones it onto
  the sidecar automatically (assuming a deploy key is configured).
- A push to any tenant project's GitHub repo — the build_agent claims
  the queue row and builds in place.

## Health checks

```bash
# From the host:
curl -sf http://172.20.1.11:4001/health && echo OK || echo DOWN

# From OpsCenter (BuildAgent.QueuePoller is processing):
fusebox-ctl ssh build-agent 'ps -ef | grep build_agent | grep -v grep'

# Toolchain inside the VM:
fusebox-ctl ssh build-agent '/root/.asdf/bin/asdf current'
```

## See also

- [build-agent.md](build-agent.md) — bootstrap-from-zero (§5.1 #21).
- [docs/manifest.md §2.2](../../docs/manifest.md) — component definition.
- [docs/manifest.md §1.3](../../docs/manifest.md) — content-addressed
  artifacts and the build cache carve-out.
- `infrastructure/roles/build_container/` — the role.
- `infrastructure/playbooks/rebuild-build-vm.yml` — the one-shot.
- `infrastructure/roles/build_container/files/init-extra.sh` — the
  in-VM init hook.

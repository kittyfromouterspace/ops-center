# Sidecar cache integrity failure

**Symptom:** The build_agent VM fails to start; `/drift` shows a swap error like
`sidecar_integrity_check_failed` or e2fsck-related error. The `BuildAgentDown`
alert fires within 5 minutes.

Fusebox runs `e2fsck -p` (automatic repair mode) on the declared `sidecar_drive`
before attaching it to a VM. Exit code 0 = clean, 1 = errors corrected (both continue
normally). Any higher exit code means unrecoverable corruption: Fusebox stops VM
configuration and surfaces the error as an actuator failure.

> **B-188 (2026-06-13): the sidecar is now a ZFS zvol, not a loose ext4 file.**
> `Project.sidecar_path` for build_agent is `/dev/zvol/rpool/build/cache` (a block
> device), created/sized by `roles/zfs` (`zfs_zvols` in
> `inventories/production/host_vars/server4.yml`), not a `dd`'d file you grow with
> `resize2fs` (the B-140 grow path is retired — resize the zvol with
> `zfs set volsize=… rpool/build/cache` then `resize2fs` *inside* the VM). The
> fusebox daemon (non-root) can `e2fsck` the device because a label-scoped udev
> rule (`/etc/udev/rules.d/90-fusebox-zvol.rules`, fs label `build-cache`) sets it
> `fusebox:fusebox`. **Snapshot before any risky change** (`zfs snapshot
> rpool/build/cache@pre-<change>`) — rollback is a `zfs rollback`, and the cache is
> now `zfs send`-able for host evacuation (B-185). Never mount the zvol on the host
> while the VM owns it (the 2026-05-22 loop-mount corruption rule still applies).

## Diagnosis

```bash
# 1. Check the swap error on /drift or via psql
ssh -p 22 root@<server_ip>
sudo -u postgres psql -d ops_center -c "
  SELECT sa.error FROM swap_attempts sa
  JOIN project_intents pi ON pi.project_id = sa.project_id
  WHERE sa.project_id = (SELECT id FROM projects WHERE slug='build_agent')
  ORDER BY sa.started_at DESC LIMIT 3;"

# 2. Check the sidecar drive directly on the host
e2fsck -n /var/lib/build_agent/cache.ext4   # -n = dry run, no changes
# exit 0 = clean, 1 = would correct, 2+ = unrecoverable
```

## Recovery

### Automatic (e2fsck exit 0 or 1)
If Fusebox's `e2fsck -p` corrected the errors (it logs this), the next reconciler
swap attempt will succeed automatically. No action needed.

### Semi-automatic (e2fsck exit 2 or 4 — unrecoverable but data intact)
Run `e2fsck` with interactive repair, then let the reconciler restart:
```bash
ssh -p 22 root@<server_ip>
e2fsck -y /var/lib/build_agent/cache.ext4   # answer yes to all repairs
# Then trigger a reconciler tick to retry the swap:
fusebox-ctl eval ':rpc.call(:"ops_center_<hash>@<ip>", OpsCenter.ControlPlane.Reconciler.Loop, :reevaluate_for_project, ["<build_agent_project_id>"])'
```

### Nuclear (ext4 unrecoverable — wipe and rebuild cache)
The sidecar holds build cache only — wiping it costs build time, not correctness
(manifest §1.3 build_agent-cache carve-out).

```bash
ssh -p 22 root@<server_ip>
ansible-playbook -i infrastructure/inventory/hosts.yml \
  infrastructure/playbooks/rebuild-build-vm.yml \
  -e wipe_cache=true \
  -l <server>
```

This recreates `cache.ext4` from scratch. The next build will re-fetch deps and
recompile (no loss of correctness, ~5-10 min extra build time).

## Resizing the sidecar (growing the cache) — B-140

**Symptom that motivates this:** builds produce a **~6.7 MB** build_agent image
instead of the healthy **~28.8 MB**, the deployed VM boots `rc=0` but the app
never runs (no QueuePoller, `build_agent_down`), and the registered tarball's
`erts-*/bin/beam.smp` is **0 bytes**. Root cause is **ENOSPC during `mix release`**
on a too-full sidecar — the write is silently truncated (B-137). `df` on the
sidecar at build time is near-100%. The durable fix is a bigger sidecar; the
build_agent release-integrity guard (`b699593`) now also fails such builds loud.

The sidecar is **grow-only** and must be resized **offline** — never touch the
backing file while a VM owns it (loop/fs-cache divergence corrupts it).

**Reproducible (Ansible).** The target size lives in
`infrastructure/roles/build_container/defaults/main.yml` as `build_cache_size_mb`
(currently **40960** / 40 GB). Bump it there, then run the role — its grow task
(`Grow sidecar cache volume to target size`) runs `e2fsck` + `truncate` +
`resize2fs` on the existing file, but **only when the VM is stopped** (it checks
`fuser` and skips with a warning otherwise). Procedure:

```bash
# 1. Stop the build VM so the sidecar is released (pause first so the
#    reconciler doesn't restart it mid-resize).
ssh -p 22 root@<server1>
PGPASSWORD=... psql -h 172.20.1.1 -p 6432 -U ops_center -d ops_center -c \
  "UPDATE project_intents SET paused=true WHERE project_id=
     (SELECT id FROM projects WHERE slug='build_agent');"
fusebox-ctl stop build-agent-<hash>        # name from: fusebox-ctl list
fuser /var/lib/build_agent/cache.ext4      # must print NOTHING (file released)

# 2. Run the role (or the manual sequence below). Then unpause — the
#    reconciler restarts the VM on the enlarged sidecar; the persistent
#    cache contents are preserved (grow-only).
PGPASSWORD=... psql ... -c \
  "UPDATE project_intents SET paused=false WHERE project_id=
     (SELECT id FROM projects WHERE slug='build_agent');"
```

**Manual equivalent (what the role's grow task runs), VM stopped:**

```bash
F=/var/lib/build_agent/cache.ext4
e2fsck -f -y "$F"          # MUST be clean before resize
truncate -s 40G "$F"       # grow the backing file (host headroom: md2, ~1.7 TB free)
resize2fs "$F"             # grow the ext4 to fill it
e2fsck -f -y "$F"          # verify
# then unpause build_agent; verify inside the VM:
fusebox-ctl eval 'IO.inspect(Fusebox.SSH.exec("build-agent-<hash>","df -h /mnt/cache"))'
# expect /dev/vdb at the new size, contents intact
```

Applied 2026-06-09: 10 GB → 40 GB (B-137 recovery / B-140).

## Sidecar missing on the host (build_agent moved, cache did not)

Symptom: every build fails at the `toolchain` step with
`asdf not installed and setup-toolchain.sh not found in /usr/local/sbin/setup-toolchain.sh or /root/setup-toolchain.sh`,
right after a build_agent swap. fusebox logged `Sidecar drive not found, skipping`
when it started the VM:

```bash
journalctl -u fusebox --since -2h | grep -E "vm=build-agent.*Sidecar"
ls -la /dev/zvol/rpool/build/cache      # missing on the host build_agent runs on
```

Cause: `Project.sidecar_path` (`/dev/zvol/rpool/build/cache`) does not exist on
the host in `target_servers`. fusebox boots the VM without `/dev/vdb`, so
`/root/.asdf` and `/build` land on the VM's throwaway rootfs. Builds keep working
until the next swap destroys that rootfs, then every build fails. Happened
2026-10-13: build_agent moved server6 → server7 on 2026-10-10 without its zvol.

Recovery:

```bash
# 1. Declare the zvol + `build-cache` udev label in the host's host_vars
#    (zfs_datasets: rpool/build; zfs_zvols: rpool/build/cache 44G mkfs_ext4
#    build-cache; zfs_fusebox_zvol_labels: build-cache), then:
ansible-playbook playbooks/deploy-zfs.yml --limit <host> --check --diff
ansible-playbook playbooks/deploy-zfs.yml --limit <host>
# 2. Optional, saves a from-source Erlang build: seed the toolchain from the old
#    host's cache (unused there, so a read-only mount is safe), into the new zvol
#    while no VM has it attached:
#    old:  mount -o ro,noload /dev/zvol/rpool/build/cache /mnt/old
#    new:  mount /dev/zvol/rpool/build/cache /mnt/new
#    tar -C /mnt/old -cf - asdf .cargo .rustup .hex .mix | gzip -1 | (ssh new) tar -C /mnt/new -xzpf -
#    then umount both.
#    Also write /build/.tool-versions on the sidecar (the cache root) with the
#    versions pinned in build_agent's build_pipeline.ex:
#      erlang 28.5.0.11
#      elixir 1.20.5-otp-28
#    cache_heal runs `rebar3 version` from /build; rebar3 is an escript, and
#    without a version file asdf exits 126 ("No version is set for command
#    escript"). setup-toolchain.sh writes /root/.tool-versions instead, which is
#    on the VM's throwaway rootfs and gone after the next swap. With it missing,
#    cache_heal's `mix local.hex` fallback also exits 126, so a cache without
#    the Hex archive (.mix/archives) fails `deps.get` in Hex.RemoteConverger.
# 3. Recreate the build_agent VM so fusebox attaches the sidecar
#    (recycle_vm build_agent, or fusebox-ctl stop the VM and let the reconciler
#    recreate it). Verify inside the VM: `mount | grep vdb`, `ls /root/.asdf/shims/mix`.
```

When moving build_agent to a new host, create the zvol there FIRST.

## Prevention

The sidecar should never be loop-mounted on the host while Firecracker owns it.
The 2026-05-22 corruption was caused by a `chroot` loop-mount of the rootfs ext4
while the VM was running. The fix (B-021): rootfs is now immutable and rebuilt by
Podman; the sidecar is mutable but only ever attached to one VM at a time via
the recreate-swap (B-057: `stop_existing: true` for sidecar projects).

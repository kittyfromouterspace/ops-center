# VM Management Runbook

## SSH Access

Hosts listen on port **22**. Log in as **`ops-agent`** with a short-lived
certificate (agents: the `mint_host_ssh_cert` MCP tool; humans: the user CA),
then `sudo`. Root login is refused from outside the WireGuard mesh and is
forced-commands-only inside it, so `ssh root@host` does not work. Per-server IPs
are a pure function of the `serverN` ordinal (`OpsCenter.Topology`); the old
i7/HDD server1/server2 (203.0.113.11 / 203.0.113.12) were decommissioned
2026-06-17 (B-168).

```bash
# server4 (203.0.113.14, DE: compute + build_server) | server5 (203.0.113.15, FI: compute)
# server6 (203.0.113.114, build host) | server7 (203.0.113.84, build host: Meili indexer)
ssh -p 22 -i <key> ops-agent@203.0.113.14     # server4
ssh -p 22 -i <key> ops-agent@203.0.113.15      # server5
ssh -p 22 -i <key> ops-agent@203.0.113.114     # server6
ssh -p 22 -i <key> ops-agent@203.0.113.84       # server7

# List VMs on a host, then SSH into a VM with THAT VM's own key (B-2848: fusebox
# generates a fresh key per VM start in its instance dir; the fleet exec_key is
# retired and removed from every host). Clean stdout, see "Running Code Inside a
# Project VM" below; fusebox-ctl ssh swallows stdout over a non-interactive outer SSH:
sudo fusebox-ctl list                    # <vm-name>  running  <fc-bridge IP>
sudo ssh -i /var/lib/firecracker/instances/<vm-name>/ssh/id_ed25519 \
  -o StrictHostKeyChecking=no root@<vm-ip>
```

## Listing and Inspecting VMs

```bash
# List all VMs
fusebox-ctl list

# VM status (JSON)
fusebox-ctl status <vm-name>

# VM serial console logs (boot/kernel/app stdout)
fusebox-ctl logs <vm-name> --lines 100
fusebox-ctl logs <vm-name> -n 50
```

## Running Code Inside a Project VM (`eval` / `rpc`)

You need this whenever someone asks you to run `bin/<app> eval '...'` or
`bin/<app> rpc '...'` against a production app (state inspection, one-off
maintenance). It comes up rarely and is easy to lose 20 minutes to, so the two
traps are written out below.

### Trap 1 — `fusebox-ctl ssh` swallows stdout

`fusebox-ctl ssh <vm> "cmd"` (and the underlying `Fusebox.SSH.exec/2`) relay the
command's stdout through the Fusebox node's group leader. Driven over a
**non-interactive** outer SSH (i.e. `ssh root@host 'fusebox-ctl ssh ...'`, which
is how you run it from a laptop), that relayed output is **silently swallowed** —
the command runs, exits 0, and you see nothing. `fusebox-ctl eval '<expr>'` is
also a dead end here: it evaluates on the **bare-metal Fusebox host node**, not
inside the VM.

**Fix: SSH straight into the VM IP with that VM's own key**, which gives you a
clean stdout channel:

```bash
# On the host, as root (sudo -i). Each VM has its own key (B-2848).
# 1. Resolve the VM name + IP (name has a content hash, IP changes per deploy)
fusebox-ctl list          # e.g. example-app-a0f9d8cab64a  running  172.20.4.45
VM=example-app-a0f9d8cab64a
KEY=/var/lib/firecracker/instances/$VM/ssh/id_ed25519

# 2. SSH directly into the VM; release binary lives at /opt/app/bin/<app>
ssh -i "$KEY" -o StrictHostKeyChecking=no root@172.20.4.45 \
  "/opt/app/bin/example_app rpc '<elixir expr>'"
```

For a long script, copy it in first (`scp -i "$KEY" x.exs root@<vm-ip>:/tmp/`)
and run `rpc 'Code.eval_file("/tmp/x.exs")'`: nested quoting through two SSH
hops otherwise eats your expression.

### Trap 2 — use `rpc`, not `eval`, for app-dependent code

`bin/<app> eval` boots a **bare BEAM without the application's supervision
tree**. Any expression that touches Req/Finch, Ecto/the repo, S3, etc. dies with
errors like `** (ArgumentError) unknown registry: Req.Finch`. Use `bin/<app> rpc`
instead — it evaluates against the **already-running** node with the full app
started. Default to `rpc`; reserve `eval` for pure, standalone expressions that
genuinely need a fresh BEAM.

### Quoting: base64 the expression

Elixir expressions contain double quotes (e.g. `inspect_state("wo")`) that get
mangled across the nested SSH layers. Base64-encode the expression and decode it
inside the VM so the inner quotes survive intact:

```bash
# Encode locally:
printf '%s' 'ExampleApp.Ingestion.JurisdictionReset.inspect_state("wo") |> IO.inspect()' | base64 -w0
# => TWFya01lc2g...

# Run it (the $(...) is wrapped so it executes in the VM, not on the host):
ssh -i "$KEY" -o StrictHostKeyChecking=no root@172.20.1.45 \
  "/opt/app/bin/example_app rpc \"\$(echo TWFya01lc2g... | base64 -d)\""
```

## VM Name Restrictions

**Firecracker v1.8** rejects instance IDs containing underscores with
`InvalidChar('_', 3)`. Only `[a-zA-Z0-9-]` is allowed. Use hyphens:

| Wrong | Correct |
|-------|---------|
| `ops_center` | `ops-center-current` |
| `build_agent` | `build-agent-v1` |

## Starting and Stopping VMs

```bash
# Start a VM (basic)
fusebox-ctl start <name> \
  --image /var/lib/firecracker/images/<image>.ext4 \
  --ip 172.20.0.12 \
  --memory 1024 \
  --cpu 2

# Start with cluster networking
fusebox-ctl start <name> \
  --image /var/lib/firecracker/images/<image>.ext4 \
  --ip 172.20.0.12 \
  --memory 1024 \
  --cpu 2 \
  --cluster-bridge br-<project-slug> \
  --cluster-ip 10.10.<network_id>.<server_index>

# Start build VM (persistent rootfs)
fusebox-ctl start build-vm \
  --image /var/lib/firecracker/images/build-container.ext4 \
  --ip 172.20.0.11 \
  --memory 4096 \
  --cpu 4 \
  --persistent

# Stop a VM
fusebox-ctl stop <vm-name>

# Force stop
fusebox-ctl stop <vm-name> --force
```

## Environment Files

```bash
# Push env file to running VM
fusebox-ctl push-env <vm-name> /etc/firecracker/<project>.env

# View env file
cat /etc/firecracker/<project>.env
```

## Image Management

The `runtime-base.ext4` image is built by Ansible and has:
- OpenSSH (bind, not dropbear), **key-only** (B-2526): `PasswordAuthentication
  no` and `KbdInteractiveAuthentication no` via
  `/etc/ssh/sshd_config.d/00-key-only.conf`. The build fails if `sshd -T` does
  not show it, or if openssh-server is older than `9.9_p2-r1` (Alpine's
  2026-11-05 musl `crypt()` password-bypass fix).
- devtmpfs mount
- Readiness signaling to fc-hostd
- **No auto-start of the app** — Fusebox SSHes in and calls `daemon`

**Rebuilding the base (security fixes, package bumps).** Built on server4 and
distributed to every fusebox peer. Non-disruptive: Fusebox caches images per
artifact hash (`<slug>_<hash>.ext4` + a ZFS golden), so a running or restarted
VM keeps its image, and **each project picks up the new base on its next new
build**. Nothing is forced.

```bash
# from infrastructure/ (laptop)
ansible-playbook playbooks/build-base-images.yml -e force_rebuild=true

# every host should then show the same hash. server7's drifts a little because
# fusebox's binscan (B-121) loop-mounts it, which rewrites superblock timestamps.
for h in 203.0.113.14 203.0.113.15 203.0.113.114 203.0.113.84; do
  ssh -p 22 root@$h 'hostname; sha256sum /var/lib/firecracker/images/runtime-base.ext4'; done

# if a peer was down during distribution (the play fails with :nodedown), re-push:
ssh -p 22 root@203.0.113.14 'fusebox-ctl distribute-prebaked /var/lib/firecracker/images/runtime-base.ext4'

# build_agent's prebaked base is rebuilt from runtime-base by the 03:00 prebake
# timer; to do it now: ssh -p 22 root@203.0.113.14 'systemctl start prebake-images'

# what a VM actually runs (from its host):
ssh -i /var/lib/firecracker/instances/<vm-name>/ssh/id_ed25519 root@<vm-ip> \
  'cat /etc/alpine-release; uname -r; apk info -v | grep ^openssh-server-[0-9]; sshd -T | grep ^passwordauth'
```

Rollback: each host keeps the previous base as
`/var/lib/firecracker/images/runtime-base.ext4.pre-b2526`. Copy it back over
`runtime-base.ext4` on every host (`cp --sparse=always`); only builds made
after that use it.

**Guest kernel** (`/var/lib/firecracker/images/vmlinux`, one per host, read at
VM boot): pinned in `roles/firecracker/defaults/main.yml` with a sha256 and a
per-version CI prefix. Upgrade = bump the pin and run
`ansible-playbook playbooks/site.yml --limit <host> --tags firecracker_kernel`
(canary server7 first). Running VMs keep their kernel; the next boot gets the
new one. Rollback = `-e firecracker_kernel_version=<old>` or copy
`vmlinux-previous` back.

```bash
# Create deploy image from runtime base + release tarball + env file
fusebox-ctl image-inject \
  /var/lib/firecracker/images/runtime-base.ext4 \
  /var/lib/firecracker/releases/<project>/<tarball>.tar.gz \
  /var/lib/firecracker/images/<project>_<version>.ext4 \
  --size 512 \
  --env-file /etc/firecracker/<project>.env

# The env file is baked into /etc/app.env inside the image;
# the init script sources it at boot via env.sh hook.
# WARNING: Without --env-file, the image has no secrets/config!

# Mount image to inspect/modify
mkdir -p /tmp/img-mount
mount -o loop /var/lib/firecracker/images/<image>.ext4 /tmp/img-mount
# ... inspect/modify ...
umount /tmp/img-mount

# Clean up old VMs and images (keep last 5)
fusebox-ctl cleanup --keep 5
```

## Upgrading Firecracker (B-2274)

The binary swap needs no downtime. A running VM keeps the binary it started with
(`readlink /proc/<pid>/exe` shows `/usr/local/bin/firecracker (deleted)`). Only
VMs started after the swap use the new version.

1. Pin the host: `firecracker_version: "<new>"` in `host_vars/<host>.yml`. Add the
   tarball sha256 to `firecracker_release_sha256s` in the role defaults; upstream
   publishes it as `<tgz>.sha256.txt`.
2. Install only the binaries:
   `ansible-playbook playbooks/site.yml --limit <host> --tags firecracker_binary`.
   The replaced binaries are kept as `/usr/local/bin/{firecracker,jailer}-v<old>`.
3. Recycle one VM that has a healthy peer elsewhere (`recycle_vm`). Check:
   - `curl --unix-socket /var/lib/firecracker/instances/<vm>/firecracker.sock http://localhost/` shows the new `vmm_version`
   - `list_vms` reports health and app probe `ok`
   - `dmesg` has no kvm or seccomp lines
4. The rest of the host's VMs move over on their next deploy or recycle.
5. When every host is on the new version, move the role default and
   `VendorArtifacts.declared_version`, then drop the host_vars pins.

**Rollback:** `install -m755 /usr/local/bin/firecracker-v<old> /usr/local/bin/firecracker`,
re-apply `setcap cap_net_admin,cap_net_raw+ep`, and recycle the affected VMs.

`/balloon` answers "Device not found" on 1.17 and "No balloon device found" on
1.8 when a VM has no balloon. Fusebox only reads the HTTP status, so the new text is harmless.

## Common VM IPs

Each host has its own fc-bridge (NOT connected across hosts). Per-server subnets
are a pure function of the ordinal (`OpsCenter.Topology`): fc-bridge =
`172.20.N.0/24`, gateway `.1`.

| Server | Public IP | fc-bridge |
|--------|-----------|-----------|
| server4 | 203.0.113.14 | 172.20.4.0/24 |
| server5 | 203.0.113.15 | 172.20.5.0/24 |
| server6 | 203.0.113.114 | 172.20.6.0/24 |
| server7 | 203.0.113.84 | 172.20.7.0/24 |

VM IPs are pool-assigned and change per deploy — **always resolve the current IP
with `fusebox-ctl list` on the host**, don't hardcode. Stable per-server host
service IPs: WG/mgmt `10.80.N.1`, fc-bridge gateway/PgBouncer/syslog
`172.20.N.1`.

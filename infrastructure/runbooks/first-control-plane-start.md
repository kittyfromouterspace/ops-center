# First control-plane start on a new fleet

The reconciler that starts every VM lives inside OpsCenter, so it cannot start
OpsCenter itself. On a fleet that has never run OpsCenter, Fusebox's
`OpsCenterWatchdog` starts the control-plane VM from a content-addressed release
and the host env file. This runbook is the order that works on a fresh fleet
(Debian 13, root-on-ZFS, two compute hosts plus a database voter).

Run every playbook from `infrastructure/` against your private inventory. Keep
`ops_center_bootstrap: true` until step 10.

## 1. Hosts, mesh, database

1. `scripts/bootstrap/root-on-zfs-bootstrap.sh` per host. If the rescue system
   hangs on reboot (network up, sshd gone), force it:
   `sync; echo b > /proc/sysrq-trigger`.
2. `playbooks/site.yml --tags common` (creates `ops` from `admin_ssh_keys`).
3. `playbooks/mesh-join.yml -l core`.
4. `playbooks/bringup-new-server-pg.yml -l compute` (the voter needs the same
   PostgreSQL install; the playbook targets `compute` only).
5. `playbooks/apply-patroni.yml`, one host at a time: the first compute host,
   then the second (two of three Raft members elect a leader and initialise
   the cluster), then the voter.
6. `playbooks/create-databases.yml`.
7. `playbooks/bringup-new-server-services.yml -l compute`, then
   `playbooks/harden.yml --limit <one host>` before the rest.

## 2. VM substrate

1. `playbooks/apply-floating-ip.yml -l compute` (where systemd-networkd manages
   the NIC the address goes into a networkd drop-in, so a networkd restart does
   not drop it).
2. `playbooks/bringup-new-server-vm.yml -l compute`.
3. `playbooks/setup-cluster-networks.yml`.
4. `playbooks/deploy-zfs.yml -l compute` (creates `rpool/firecracker/golden`
   etc.; the ZFS clone path for the control plane needs them).

## 3. Fusebox

Clone `ops-center-host` next to `ops-center` (the fusebox role copies
`fusebox-ctl` and `fusebox-priv` from it). Build a glibc release matching the
host (Erlang/Elixir as in its `.tool-versions`; `cargo` and `rustc` for the
`px` NIF), stage it on the first compute host and deploy:

```bash
tar czf /tmp/fusebox-release.tar.gz -C _build/prod/rel fusebox/   # on the host
ansible-playbook -i <inventory> playbooks/build-and-deploy-fusebox.yml
```

Check: `sudo fusebox-ctl doctor` on each host lists the other as a peer.

## 4. Images and the release

1. `playbooks/build-base-images.yml` (runtime-base, distributed to peers).
2. Build the OpsCenter release for musl (the VM image is Alpine), e.g. in
   `hexpm/elixir:<elixir>-erlang-<otp>-alpine-<ver>` with `git build-base`.
   `picosat_elixir` includes `<sys/unistd.h>`, which musl lacks: add
   `echo '#include <unistd.h>' > /usr/include/sys/unistd.h` in the build
   container. Then `mix assets.deploy && mix release`.
3. Pack it with a top-level directory (Fusebox strips one level):
   `tar czf ops_center.tar.gz -C _build/prod/rel ops_center/`.
4. Store it content-addressed and distribute it:

```bash
SHA=$(sha256sum ops_center.tar.gz | cut -d' ' -f1)
install -o fusebox -g fusebox -m 0644 ops_center.tar.gz \
  /var/lib/firecracker/artifacts/ops_center/$SHA.tar.gz
fusebox-ctl distribute-prebaked /var/lib/firecracker/artifacts/ops_center/$SHA.tar.gz
```

## 5. First TLS certificate

HAProxy will not load its config without the default certificate, and the
HTTP-01 challenge reaches certbot through HAProxy. Break the loop with a
short-lived self-signed certificate under the expected name on every compute
host (`/etc/haproxy/certs/<haproxy_default_cert>`, `root:fusebox`, 0640), then
`fusebox-ctl eval "IO.inspect(Fusebox.HAProxy.assemble_and_reload())"`.
Verify `/.well-known/acme-challenge/` answers on every public address, run
`certbot ... --dry-run`, then the real command from `roles/haproxy` on the ACME
authority. Its deploy hook installs the certificate and distributes it to the
peers through Fusebox.

## 6. Start the control plane

```bash
ansible-playbook -i <inventory> playbooks/sync-ops-center-env.yml \
  -e ops_center_artifact_hash=$SHA
```

This adds `ARTIFACT_HASH`/`CONFIG_HASH`/`SERVER_NAME` to
`/etc/firecracker/ops_center.env`. Within 30 s the watchdog on each compute host
starts `ops-center-<SHA[0:12]>` at `FUSEBOX_CONTROL_PLANE_VM_IP`, runs the
migrations and polls `/health`. Start one host first if you want a single
replica to run the first migration.

Check: `curl http://<vm ip>:4000/health` reports `"status":"ok"` and no missing
cluster nodes. If `be_ops_center` routes a placeholder domain, delete
`/etc/haproxy/services.d/ops_center.cfg` and re-run
`Fusebox.HAProxy.register_ops_center_cluster()` (the routed domain is sticky
once written).

## 7. After the first boot

1. `playbooks/create-databases.yml` again (table grants need the tables).
2. `playbooks/register-platform.yml` registers every host of the inventory, and
   OpsCenter, the builder and the host agent as system projects. It is safe to
   run again and restarts nothing. The projects start paused; only admins see
   them, under Missions > Platform. You can bind secrets to them right away, but
   a paused project does not apply them.
3. The first admin, from inside the control-plane VM
   (`set -a; . /etc/app.env; set +a; /opt/app/bin/ops_center rpc ...`):
   `OpsCenter.Release.Bootstrap.create_admin("you@example.org")`
   prints a generated password once. Run it yourself; public sign-up is off.
4. The builder: `playbooks/bootstrap-builder.yml`, see `build-agent.md`.
5. Set `ops_center_bootstrap: false` and re-run
   `playbooks/site.yml --tags ssh_hardening` so `host_admins` reads the roster
   from OpsCenter. From here the reconciler and Fusebox EnvBuilder own the env
   file; do not re-run `sync-ops-center-env.yml`.

If you must re-render it anyway (for example, to turn on mail before the
reconciler manages that setting), always pass the running hash:
`-e ops_center_artifact_hash=<sha of the running release>`. Without it the
playbook writes the file without `ARTIFACT_HASH`/`CONFIG_HASH`, and the watchdog
then has no control-plane VM to keep alive. The running VM only reads the new
env on its next start: stop it with `fusebox-ctl stop` on one host at a time and
let the watchdog start it again, then check `/health` before the other host.

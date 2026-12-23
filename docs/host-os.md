# Host operating system

| OS | Status | Notes |
|---|---|---|
| **Debian 13 (trixie)** | **Recommended** | Stock 6.12 LTS kernel from `trixie-security`; OpenZFS 2.4 from `trixie-backports` (DKMS); classic sudo; systemd-networkd; `ssh.service`. AppArmor on by default. |
| Ubuntu 26.04 LTS (resolute) | Supported | Distro ZFS; `sudo-rs` re-pointed to classic sudo by `roles/common`; netplan; socket-activated ssh (`ssh.socket`). |

Debian is the default because security fixes reach it quickly through the
Debian security team, and it carries no snap, sudo-rs, netplan or Ubuntu Pro
layers to work around. Both are tested; a fleet may mix them.

Firecracker guests are unaffected: their images are built separately
(`roles/firecracker_image`) and do not follow the host OS.

## Installing a host

Bare-metal hosts are installed root-on-ZFS from a rescue/live system with
`infrastructure/scripts/bootstrap/root-on-zfs-bootstrap.sh`:

```sh
export DISTRO=debian            # or ubuntu
export TARGET_HOSTNAME=server1
export BOOT_DISKS="/dev/disk/by-id/<disk-a> /dev/disk/by-id/<disk-b>"
# optional: DISK_HOT=/dev/disk/by-id/<ssd>  DISK_COLD=/dev/disk/by-id/<hdd>
./root-on-zfs-bootstrap.sh plan        # review the resolved config
./root-on-zfs-bootstrap.sh pools       # DESTRUCTIVE
./root-on-zfs-bootstrap.sh system
./root-on-zfs-bootstrap.sh configure
./root-on-zfs-bootstrap.sh finish      # then reboot from disk
```

Then run the Ansible playbooks against the host as usual. The roles branch on
`ansible_facts.distribution` where the two distros differ:

| Area | Debian 13 | Ubuntu 26.04 |
|---|---|---|
| `roles/common` sudo | classic sudo (default) | alternatives re-pointed from sudo-rs |
| `roles/common` unattended-upgrades | `Origins-Pattern`: main, `-updates`, `-security` | `Allowed-Origins`, incl. ESM pockets (inert without Ubuntu Pro) |
| `roles/ssh_hardening` | `ssh.service`, ports from the `sshd_config.d` drop-in | `ssh.socket` override |
| PGDG repository | `trixie-pgdg` | `resolute-pgdg` |

## ZFS pool compatibility

Every pool the bootstrap creates pins `compatibility=` (`grub2` for `bpool`,
`openzfs-2.3-linux` for the rest), so hosts on different OpenZFS versions can
still import and `zfs receive` each other's pools. `roles/zfs` fails the play
if any pool has an **active** feature outside `zfs_feature_allowlist`
(B-2724). Never `zpool upgrade` a fleet pool.

## Vulnerability scanning

The host package scan picks its advisory feed from the host's reported
os-release (`name`, `version_id`, `codename`):

- **Ubuntu** — Canonical's USN OVAL per codename (authoritative), with OSV
  `Ubuntu:<version>` compared in parallel.
- **Debian** — OSV `Debian:<major>` (DSA/DLA advisories).

A host whose distro is not one of these, or that reports no codename, is
**not scanned** and its alerts are held. It is never treated as clean.

## AppArmor

`roles/apparmor` ships a profile for haproxy in **complain** mode: accesses
outside the profile are logged, not denied. Review the denials (journald /
VictoriaLogs, `apparmor="ALLOWED"`), then set
`apparmor_profiles.haproxy.mode: enforce`.

The profile attaches to `/usr/sbin/haproxy`, so it also confines the
read-replica proxy (`pg-replica-proxy.service`). It covers that proxy's pid
file, stats socket and external health check (`pg-replica-check`, which runs
`patroni-quorum-leader` under python3). The check runs under the haproxy
profile itself, because HAProxy sets no_new_privs and the kernel refuses a
switch to a child profile.

Some accesses happen only on a start, a reload or a deploy, so a quiet steady
state does not prove the profile complete (B-5219). The profile covers them:
the socket bind sequence (`<sock>.<pid>.tmp`, a hard link to `<sock>.<pid>.bak`,
then a rename) for the main stats socket, the master CLI socket and the replica
proxy's socket; the start-up DMI reads; and Ansible's `validate: haproxy -c`,
which reads its temp file in the remote user's `~/.ansible/tmp` as root
(`capability dac_read_search`). Before enforce, restart each instance and run a
validating play in complain mode, and check that no haproxy-profile ALLOWED
lines appear.

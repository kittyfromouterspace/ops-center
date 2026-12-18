#!/usr/bin/env bash
#
# root-on-zfs-bootstrap.sh — install Debian 13 (default) or Ubuntu 26.04 with
# root-on-ZFS onto a bare-metal box booted into a rescue/live system (B-2726).
#
# BIOS/legacy boot: a GRUB-readable boot pool (`bpool`), a root pool (`rpool`),
# GRUB on every boot disk, and optional data pools (`hot` SSD, `cold` HDD).
# Pre-Ansible: run once from the rescue system. The Ansible roles (common,
# ssh_hardening, wireguard, nftables, zfs, ...) take over after first boot.
#
# Everything site-specific is a parameter. Nothing here names a provider,
# address or host. Review, then run the phases one at a time:
#
#   ./root-on-zfs-bootstrap.sh plan       # print the resolved config, change nothing
#   ./root-on-zfs-bootstrap.sh pools      # DESTRUCTIVE: wipe, partition, create pools
#   ./root-on-zfs-bootstrap.sh system     # debootstrap the distro into the root pool
#   ./root-on-zfs-bootstrap.sh configure  # chroot: kernel, ZFS, GRUB, ssh, network
#   ./root-on-zfs-bootstrap.sh finish     # export pools; then reboot out of rescue
#
# Parameters (environment):
#   TARGET_HOSTNAME  required  hostname of the installed system
#   BOOT_DISKS       required  one or two /dev/disk/by-id paths (two = mirror)
#   DISTRO           debian|ubuntu                        (default: debian)
#   RELEASE          codename                (default: trixie / resolute)
#   MIRROR           apt mirror URL       (default: the distro's own CDN)
#   DISK_HOT         optional by-id path: SSD pool for VM images + search index
#   DISK_COLD        optional by-id path: HDD pool for artifacts, logs, backups
#   WITH_POSTGRES    true|false: create rpool/postgres     (default: true)
#   ZFS_COMPAT       compatibility= for rpool and data pools
#                                       (default: openzfs-2.3-linux, see below)
#   NIC              interface name in the installed system (default: eth0;
#                    net.ifnames=0 makes the first NIC eth0)
#
# ZFS compatibility (B-2724): every pool is created with an explicit
# `compatibility=` so a newer OpenZFS never silently enables features an older
# host (or a fallback to the distro's stock ZFS) cannot import or receive. bpool
# is always `grub2`. Do not `zpool upgrade` these pools; the zfs role's feature
# guard fails the play if a pool enables a feature outside its allowlist.
#
# Rescue ZFS: the rescue system must be able to `modprobe zfs`. If yours needs a
# helper to build the module first, set ZFS_RESCUE_SETUP to that command.
set -euo pipefail

DISTRO="${DISTRO:-debian}"
case "$DISTRO" in
  debian) RELEASE="${RELEASE:-trixie}";   MIRROR="${MIRROR:-http://deb.debian.org/debian}" ;;
  ubuntu) RELEASE="${RELEASE:-resolute}"; MIRROR="${MIRROR:-http://archive.ubuntu.com/ubuntu}" ;;
  *) echo "DISTRO must be debian or ubuntu (got: $DISTRO)" >&2; exit 2 ;;
esac

TARGET_HOSTNAME="${TARGET_HOSTNAME:-}"
read -r -a DISKS <<< "${BOOT_DISKS:-}"
DISK_HOT="${DISK_HOT:-}"
DISK_COLD="${DISK_COLD:-}"
WITH_POSTGRES="${WITH_POSTGRES:-true}"
ZFS_COMPAT="${ZFS_COMPAT:-openzfs-2.3-linux}"
NIC="${NIC:-eth0}"
ROOT_DS="rpool/ROOT/${DISTRO}"
BOOT_DS="bpool/BOOT/${DISTRO}"
MNT="${MNT:-/mnt}"

log() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }

validate() {
  [ -n "$TARGET_HOSTNAME" ] || die "TARGET_HOSTNAME is required"
  [[ "$TARGET_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "invalid TARGET_HOSTNAME: $TARGET_HOSTNAME"
  case "${#DISKS[@]}" in 1|2) ;; *) die "BOOT_DISKS needs one or two disks (got ${#DISKS[@]})" ;; esac
  for d in "${DISKS[@]}" $DISK_HOT $DISK_COLD; do
    [[ "$d" == /dev/disk/by-id/* ]] || die "use stable /dev/disk/by-id paths, not: $d"
  done
  case "$WITH_POSTGRES" in true|false) ;; *) die "WITH_POSTGRES must be true or false" ;; esac
}

# vdev spec for a pool over partition N of the boot disks: mirror when two.
vdevs() {
  local part="$1"
  if [ "${#DISKS[@]}" -eq 2 ]; then
    echo "mirror ${DISKS[0]}-part${part} ${DISKS[1]}-part${part}"
  else
    echo "${DISKS[0]}-part${part}"
  fi
}

ensure_zfs() {
  if modprobe zfs 2>/dev/null; then return; fi
  if [ -n "${ZFS_RESCUE_SETUP:-}" ]; then
    log "Preparing ZFS in the rescue: $ZFS_RESCUE_SETUP"
    bash -c "$ZFS_RESCUE_SETUP"
    hash -r; ldconfig || true
  fi
  modprobe zfs || die "ZFS module unavailable in the rescue system (set ZFS_RESCUE_SETUP)"
}

ensure_compat_file() {
  local f
  for f in "/usr/share/zfs/compatibility.d/$ZFS_COMPAT" "/etc/zfs/compatibility.d/$ZFS_COMPAT"; do
    [ -e "$f" ] && return 0
  done
  die "compatibility file '$ZFS_COMPAT' not found in this OpenZFS; pick one from /usr/share/zfs/compatibility.d"
}

phase_plan() {
  validate
  cat <<PLAN
distro        $DISTRO $RELEASE  ($MIRROR)
hostname      $TARGET_HOSTNAME
boot disks    ${DISKS[*]}  ($([ "${#DISKS[@]}" -eq 2 ] && echo mirror || echo single))
hot / cold    ${DISK_HOT:-<none: on rpool>} / ${DISK_COLD:-<none: on rpool>}
postgres ds   $WITH_POSTGRES
datasets      $ROOT_DS  $BOOT_DS
compatibility bpool=grub2  rpool/hot/cold=$ZFS_COMPAT
network       $NIC via $([ "$DISTRO" = debian ] && echo systemd-networkd || echo netplan) (DHCPv4)
PLAN
}

phase_pools() {
  validate
  ensure_zfs
  ensure_compat_file
  mkdir -p /etc/zfs
  log "DESTRUCTIVE: wiping ${DISKS[*]} $DISK_HOT $DISK_COLD"
  for d in "${DISKS[@]}" $DISK_HOT $DISK_COLD; do
    wipefs -a "$d" || true
    sgdisk --zap-all "$d" || true
  done

  log "Partitioning boot disks (BIOS boot + bpool + rpool)"
  for d in "${DISKS[@]}"; do
    sgdisk -n1:1M:+2M -t1:EF02 "$d"
    sgdisk -n2:0:+2G  -t2:BE00 "$d"
    sgdisk -n3:0:0    -t3:BF00 "$d"
  done
  partprobe; sleep 2

  log "bpool (compatibility=grub2)"
  # shellcheck disable=SC2046
  zpool create -f -o ashift=12 -o compatibility=grub2 -o cachefile=/etc/zfs/zpool.cache \
    -O devices=off -O acltype=posixacl -O xattr=sa -O compression=lz4 \
    -O normalization=formD -O relatime=on -O canmount=off -O mountpoint=/boot -R "$MNT" \
    bpool $(vdevs 2)

  log "rpool (compatibility=$ZFS_COMPAT)"
  # shellcheck disable=SC2046
  zpool create -f -o ashift=12 -o compatibility="$ZFS_COMPAT" -o cachefile=/etc/zfs/zpool.cache \
    -O acltype=posixacl -O xattr=sa -O dnodesize=auto -O compression=lz4 \
    -O normalization=formD -O relatime=on -O canmount=off -O mountpoint=/ -R "$MNT" \
    rpool $(vdevs 3)

  log "Root and boot datasets"
  zfs create -o canmount=off -o mountpoint=none rpool/ROOT
  zfs create -o canmount=off -o mountpoint=none bpool/BOOT
  zfs create -o canmount=noauto -o mountpoint=/ "$ROOT_DS"
  zfs mount "$ROOT_DS"
  zfs create -o mountpoint=/boot "$BOOT_DS"
  for ds in home var var/log var/lib; do zfs create "rpool/${ds}"; done
  if [ "$WITH_POSTGRES" = true ]; then
    zfs create -o recordsize=16k -o mountpoint=/var/lib/postgresql rpool/postgres
  fi

  local hot=rpool cold=rpool
  if [ -n "$DISK_HOT" ]; then
    log "hot pool (SSD)"
    zpool create -f -o ashift=12 -o compatibility="$ZFS_COMPAT" -o cachefile=/etc/zfs/zpool.cache \
      -O compression=lz4 -O acltype=posixacl -O xattr=sa -O relatime=on -O canmount=off \
      -R "$MNT" hot "$DISK_HOT"
    hot=hot
  fi
  zfs create -o mountpoint=/var/lib/firecracker "$hot/firecracker"
  zfs create -o mountpoint=/var/lib/meilisearch "$hot/meili"

  if [ -n "$DISK_COLD" ]; then
    log "cold pool (HDD)"
    zpool create -f -o ashift=12 -o compatibility="$ZFS_COMPAT" -o cachefile=/etc/zfs/zpool.cache \
      -O compression=zstd -O acltype=posixacl -O xattr=sa -O relatime=on -O canmount=off \
      -R "$MNT" cold "$DISK_COLD"
    cold=cold
    zfs create -o mountpoint=/var/backups/zfs cold/backups
  fi
  zfs create -o mountpoint=/var/lib/firecracker/artifacts "$cold/artifacts"
  zfs create -o mountpoint=/var/lib/victorialogs "$cold/vlogs"

  log "Pools created"; zpool status; zfs list
}

phase_system() {
  validate
  log "debootstrap $DISTRO $RELEASE (minbase) into $MNT"
  command -v debootstrap >/dev/null || apt-get -qq install -y debootstrap
  if [ "$DISTRO" = ubuntu ] && [ ! -e "/usr/share/debootstrap/scripts/$RELEASE" ]; then
    # An older rescue debootstrap may not know a new Ubuntu codename yet; the
    # script layout is shared, so alias it to one it does know.
    ln -sf gutsy "/usr/share/debootstrap/scripts/$RELEASE"
  fi
  debootstrap --variant=minbase "$RELEASE" "$MNT" "$MIRROR"
  echo "$TARGET_HOSTNAME" > "$MNT/etc/hostname"
  printf '127.0.0.1 localhost\n127.0.1.1 %s\n' "$TARGET_HOSTNAME" > "$MNT/etc/hosts"
  log "Base system staged. Next: configure"
}

write_sources() {
  if [ "$DISTRO" = debian ]; then
    cat <<SRC
Types: deb
URIs: $MIRROR
Suites: $RELEASE $RELEASE-updates $RELEASE-backports
Components: main contrib non-free-firmware

Types: deb
URIs: http://security.debian.org/debian-security
Suites: $RELEASE-security
Components: main contrib non-free-firmware
SRC
  else
    cat <<SRC
Types: deb
URIs: $MIRROR
Suites: $RELEASE $RELEASE-updates $RELEASE-security
Components: main restricted universe multiverse
SRC
  fi
}

phase_configure() {
  validate
  log "Configure in chroot: kernel, ZFS, GRUB (BIOS), ssh, network"
  mkdir -p "$MNT/etc/apt/sources.list.d" "$MNT/etc/zfs" "$MNT/root/.ssh"
  rm -f "$MNT/etc/apt/sources.list" "$MNT/etc/apt/sources.list.d/"*.sources
  write_sources > "$MNT/etc/apt/sources.list.d/$DISTRO.sources"

  # Pool cache and hostid: without the cache the initramfs cannot import the
  # pools; with a different hostid it refuses them as "in use by another system".
  for p in rpool bpool ${DISK_HOT:+hot} ${DISK_COLD:+cold}; do
    zpool set cachefile=/etc/zfs/zpool.cache "$p"
  done
  cp /etc/zfs/zpool.cache "$MNT/etc/zfs/zpool.cache"
  if [ -e /etc/hostid ]; then cp /etc/hostid "$MNT/etc/hostid"; else zgenhostid -f -o "$MNT/etc/hostid" "$(hostid)"; fi

  # Operator SSH key from the rescue session, so the box is reachable after boot.
  cp /root/.ssh/authorized_keys "$MNT/root/.ssh/authorized_keys" 2>/dev/null || true
  chmod 700 "$MNT/root/.ssh"

  local base_pkgs="systemd-sysv locales ca-certificates curl gdisk dosfstools sudo python3 openssh-server grub-pc iproute2 iputils-ping systemd-timesyncd cron logrotate less acl"
  local kernel_pkgs zfs_install network_setup
  if [ "$DISTRO" = debian ]; then
    kernel_pkgs="linux-image-amd64 linux-headers-amd64"
    # OpenZFS from backports keeps send/recv feature-compatible with hosts on
    # newer OpenZFS; DKMS builds against the stock (security-supported) kernel.
    zfs_install="apt-get install -y --no-install-recommends -t $RELEASE-backports zfs-dkms zfsutils-linux zfs-initramfs"
    network_setup="mkdir -p /etc/systemd/network
printf '[Match]\nName=$NIC\n\n[Network]\nDHCP=ipv4\n' > /etc/systemd/network/10-$NIC.network
apt-get install -y --no-install-recommends systemd-resolved
systemctl enable systemd-networkd systemd-resolved"
  else
    kernel_pkgs="linux-image-generic linux-headers-generic"
    zfs_install="apt-get install -y --no-install-recommends zfsutils-linux zfs-initramfs"
    network_setup="apt-get install -y --no-install-recommends netplan.io
printf 'network:\n  version: 2\n  ethernets:\n    $NIC:\n      dhcp4: true\n' > /etc/netplan/01-netcfg.yaml
chmod 600 /etc/netplan/01-netcfg.yaml"
  fi

  local grub_targets="${DISKS[*]}"
  cat > "$MNT/root/inside-chroot.sh" <<CHROOT
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
ln -sf /proc/self/mounts /etc/mtab
apt-get update
echo 'locales locales/default_environment_locale select en_US.UTF-8' | debconf-set-selections
echo 'locales locales/locales_to_be_generated multiselect en_US.UTF-8 UTF-8' | debconf-set-selections
apt-get install -y --no-install-recommends $base_pkgs $kernel_pkgs
$zfs_install
$network_setup
# ZFS root; net.ifnames=0 keeps the first NIC named eth0 whatever the board.
sed -i 's|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX="root=ZFS=$ROOT_DS net.ifnames=0 biosdevname=0"|' /etc/default/grub
update-initramfs -c -k all
update-grub
for d in $grub_targets; do grub-install "\$d"; done
systemctl enable zfs.target zfs-import-cache zfs-import.target zfs-mount ssh
CHROOT

  for fs in proc sys dev dev/pts; do mount --rbind "/$fs" "$MNT/$fs"; done
  chroot "$MNT" /bin/bash /root/inside-chroot.sh
  rm -f "$MNT/root/inside-chroot.sh"
  for fs in dev/pts dev sys proc; do umount -lf "$MNT/$fs" 2>/dev/null || true; done
  log "Configured. Next: finish, then reboot."
}

phase_finish() {
  log "Exporting pools"
  umount -lf "$MNT/boot" 2>/dev/null || true
  zpool export -a || die "export failed: check for busy mounts"
  log "Done. Reboot out of the rescue system and boot from disk."
  echo "Some rescue systems (seen on Hetzner) hang on a normal reboot after this:"
  echo "network up, sshd gone, the disk never booted. Force it instead:"
  echo "  sync; echo 1 > /proc/sys/kernel/sysrq; echo b > /proc/sysrq-trigger"
}

case "${1:-}" in
  plan)      phase_plan ;;
  pools)     phase_pools ;;
  system)    phase_system ;;
  configure) phase_configure ;;
  finish)    phase_finish ;;
  *) echo "usage: $0 {plan|pools|system|configure|finish}" >&2; exit 2 ;;
esac

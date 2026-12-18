#!/bin/sh
# B-1740: when /var/log is its own mount (rpool/var/log on this fleet), a
# /var/log/journal directory on the ROOT filesystem underneath it is found by
# systemd-journald at early boot — before var-log.mount — and journald keeps
# writing into it for the whole boot, hidden by the mount. `journalctl` reads
# the mounted dataset and sees only stale files: no current boot, no previous
# boot, `--since` returns nothing. (Found 2026-10-04: server4's journald fd was
# on the root fs while /var/log/journal was a different device.)
#
# Fix, idempotent: make journald reopen the now-mounted directory, move the
# hidden journal files into it (their history becomes readable), and remove
# the underlay directory so future boots start volatile in /run and are flushed
# to the dataset after var-log.mount. Prints "moved N" when it changed anything.
set -eu

mountpoint -q /var/log || { echo "clean: /var/log is not a separate mount"; exit 0; }

peek=$(mktemp -d)
mount --bind / "$peek"
cleanup() { umount "$peek" 2>/dev/null || true; rmdir "$peek" 2>/dev/null || true; }
trap cleanup EXIT

under="$peek/var/log/journal"
if [ ! -d "$under" ]; then
  echo "clean: no journal directory under the /var/log mount"
  exit 0
fi

# journald must stop writing into the underlay before its files are moved.
systemctl restart systemd-journald
sleep 2

n=0
stamp=$(date +%s)
for f in "$under"/*/*.journal "$under"/*/*.journal~; do
  [ -e "$f" ] || continue
  dir=/var/log/journal/$(basename "$(dirname "$f")")
  mkdir -p "$dir"
  name=$(basename "$f")
  case "$name" in
    system.journal|user-*.journal) name="${name%.journal}@underlay-$stamp-$n.journal~" ;;
  esac
  mv -n "$f" "$dir/$name"
  n=$((n + 1))
done

rm -rf "$under"
systemd-tmpfiles --create --prefix /var/log/journal >/dev/null 2>&1 || true
journalctl --flush >/dev/null 2>&1 || true
echo "moved $n"

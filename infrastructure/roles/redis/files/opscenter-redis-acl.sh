#!/bin/sh
# Redis ACL bootstrap (B-5085) — managed by Ansible (roles/redis).
#
# Creates the two service users, then turns the open `default` user off
# (or keeps it open when ENFORCE=false), and saves the aclfile. Idempotent.
#
#   env:   REDIS_CONTAINER REDIS_BIND REDIS_PORT ADMIN_USER REPL_USER ENFORCE
#   stdin: line 1 admin password, line 2 replication password
#
# Passwords reach redis-cli over stdin and are stored as sha256 hashes, so
# none appears in a process list. Output: CHANGED or UNCHANGED, never a
# password. Exit 0 on success.
set -eu

for v in REDIS_CONTAINER REDIS_BIND REDIS_PORT ADMIN_USER REPL_USER ENFORCE; do
  eval "val=\${$v:-}"
  if [ -z "$val" ]; then
    echo "missing $v" >&2
    exit 2
  fi
done

IFS= read -r ADMIN_PW || true
IFS= read -r REPL_PW || true

for pw in "$ADMIN_PW" "$REPL_PW"; do
  case "$pw" in
    "" | *[!A-Za-z0-9]*)
      echo "passwords must be non-empty letters and digits" >&2
      exit 2
      ;;
  esac
done

cli() {
  podman exec -i "$REDIS_CONTAINER" redis-cli --no-auth-warning -h "$REDIS_BIND" -p "$REDIS_PORT"
}

sha() { printf %s "$1" | sha256sum | cut -d' ' -f1; }

i=0
until printf 'PING\n' | cli 2>/dev/null | grep -q -e PONG -e NOAUTH; do
  i=$((i + 1))
  if [ "$i" -ge 30 ]; then
    echo "redis on $REDIS_BIND:$REDIS_PORT not answering" >&2
    exit 1
  fi
  sleep 1
done

# Already bootstrapped: log in as admin. Fresh or upgraded: `default` is open.
login=""
if printf 'AUTH %s %s\n' "$ADMIN_USER" "$ADMIN_PW" | cli 2>/dev/null | grep -qx OK; then
  login="AUTH $ADMIN_USER $ADMIN_PW"
fi

acl_list() {
  { [ -n "$login" ] && echo "$login"; echo "ACL LIST"; } | cli | grep -vx OK | sha256sum
}

before=$(acl_list)

if [ "$ENFORCE" = true ]; then
  default_rule="ACL SETUSER default reset"
else
  default_rule="ACL SETUSER default on nopass ~* &* +@all"
fi

out=$(
  {
    [ -n "$login" ] && echo "$login"
    echo "ACL SETUSER $ADMIN_USER on resetpass #$(sha "$ADMIN_PW") ~* &* +@all"
    echo "ACL SETUSER $REPL_USER on resetpass #$(sha "$REPL_PW") resetkeys resetchannels -@all +psync +replconf +ping"
    # Log in as admin before `default` goes away under this connection.
    echo "AUTH $ADMIN_USER $ADMIN_PW"
    echo "$default_rule"
    echo "ACL SAVE"
  } | cli
)

expected=5
[ -n "$login" ] && expected=6
oks=$(printf '%s\n' "$out" | grep -cx OK || true)
if [ "$oks" -ne "$expected" ]; then
  echo "ACL bootstrap failed ($oks of $expected commands OK):" >&2
  printf '%s\n' "$out" | grep -vx OK >&2
  exit 1
fi

login="AUTH $ADMIN_USER $ADMIN_PW"

if [ "$ENFORCE" = true ]; then
  if printf 'PING\n' | cli 2>/dev/null | grep -qx PONG; then
    echo "default user still answers without a login" >&2
    exit 1
  fi
fi

after=$(acl_list)
if [ "$before" = "$after" ]; then echo UNCHANGED; else echo CHANGED; fi

#!/usr/bin/env bash
# Port-knocking client for hosts with external_access.ssh.knock enabled (B-4963).
#
#   ssh-knock.sh HOST [SEQUENCE]              knock, then connect yourself:
#                                             ssh -p <port> user@HOST
#   ssh-knock.sh --proxy HOST PORT [SEQUENCE] knock, then become the connection
#                                             (ssh ProxyCommand; needs nc)
#
# SEQUENCE is comma-separated ("7001,7002,7003"); when omitted or empty it is
# read from $OPS_SSH_KNOCK. Keep it out of shell history and git: it lives in
# the vault as vault_ssh_knock_sequence.
#
# ssh / Ansible: put this in your inventory (group_vars/all.yml) so every
# connection knocks first, e.g.
#   ansible_ssh_common_args: >-
#     -o ProxyCommand="/path/to/ops-center/infrastructure/scripts/ssh-knock.sh --proxy %h %p"
# with OPS_SSH_KNOCK exported in the shell that runs ansible-playbook.
#
# Each knock is a TCP connection attempt that the host drops; we wait at most
# KNOCK_WAIT seconds (default 1) per port and pause KNOCK_GAP (default 0.3)
# between them. Knocking is noise reduction, not authentication.
set -euo pipefail

proxy=false
if [ "${1:-}" = "--proxy" ]; then proxy=true; shift; fi

host="${1:?usage: ssh-knock.sh [--proxy] HOST [PORT] [SEQUENCE]}"
if $proxy; then
  port="${2:?--proxy needs HOST PORT}"
  seq="${3:-}"
else
  seq="${2:-}"
fi
seq="${seq:-${OPS_SSH_KNOCK:-}}"

if [ -z "$seq" ]; then
  echo "ssh-knock: no knock sequence (argument or OPS_SSH_KNOCK)" >&2
  exit 2
fi

IFS=',' read -r -a ports <<<"$seq"
for p in "${ports[@]}"; do
  p="${p// /}"
  case "$p" in
    '' | *[!0-9]*) echo "ssh-knock: bad port '$p'" >&2; exit 2 ;;
  esac
  timeout "${KNOCK_WAIT:-1}" bash -c "exec 3<>/dev/tcp/$host/$p" 2>/dev/null || true
  sleep "${KNOCK_GAP:-0.3}"
done

if $proxy; then
  command -v nc >/dev/null || { echo "ssh-knock: --proxy needs nc (netcat)" >&2; exit 2; }
  exec nc "$host" "$port"
fi

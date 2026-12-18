#!/bin/bash
# B-194: add the fusebox meili-replication SSH private key to the Ansible vault.
# The matching public key is non-secret and lives in roles/fusebox/defaults
# (fusebox_replication_public_key). Run from: infrastructure/
#
#   bash scripts/add-fusebox-replication-key.sh /path/to/private_key
#
# Idempotent: re-running with the key already present is a no-op.

set -euo pipefail

VAULT_FILE="group_vars/vault.yml"
VAULT_PW=".vault-password"
KEY="vault_fusebox_replication_private_key"
PRIV="${1:?usage: add-fusebox-replication-key.sh <private_key_file>}"

[ -f "$PRIV" ] || { echo "no such key file: $PRIV" >&2; exit 1; }

TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT

ansible-vault view "$VAULT_FILE" > "$TMP"

if grep -q "^${KEY}:" "$TMP"; then
  echo "Key ${KEY} already in vault — skipping"
  exit 0
fi

{
  echo ""
  echo "# B-194: fusebox host↔host meili ZFS-replication SSH private key."
  echo "# Public half: roles/fusebox/defaults (fusebox_replication_public_key),"
  echo "# installed in each host's root authorized_keys with a forced 'zfs recv' command."
  echo "${KEY}: |"
  sed 's/^/  /' "$PRIV"
} >> "$TMP"

cp "$VAULT_FILE" "${VAULT_FILE}.bak"
ansible-vault encrypt --output "$VAULT_FILE" "$TMP"
echo "Added ${KEY} to vault (backup: ${VAULT_FILE}.bak)"

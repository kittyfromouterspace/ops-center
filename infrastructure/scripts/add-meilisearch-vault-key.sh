#!/bin/bash
# Add vault_meilisearch_master_key to the Ansible vault.
# Run from: infrastructure/
#
# Usage: bash scripts/add-meilisearch-vault-key.sh

set -euo pipefail

VAULT_FILE="group_vars/vault.yml"
VAULT_PW=".vault-password"
KEY="vault_meilisearch_master_key"
VALUE="i9+Xo7Mlq+RXosPbz1o2sjk+xmk2mScoJSNscXPsXss"

if ! command -v ansible-vault &>/dev/null; then
  echo "ERROR: ansible-vault not found (Python env issue on this machine)."
  echo "Manually add to $VAULT_FILE:"
  echo ""
  echo "  ${KEY}: \"${VALUE}\""
  echo ""
  echo "To decrypt/edit:"
  echo "  ansible-vault edit --vault-password-file ${VAULT_PW} ${VAULT_FILE}"
  exit 1
fi

# Decrypt to temp, append, re-encrypt
TMP=$(mktemp)
trap "rm -f ${TMP}" EXIT

ansible-vault view --vault-password-file "${VAULT_PW}" "${VAULT_FILE}" > "${TMP}"

if grep -q "${KEY}" "${TMP}"; then
  echo "Key ${KEY} already exists in vault — skipping"
  exit 0
fi

echo "" >> "${TMP}"
echo "# Meilisearch master key (Podman container auth)" >> "${TMP}"
echo "${KEY}: \"${VALUE}\"" >> "${TMP}"

cp "${VAULT_FILE}" "${VAULT_FILE}.bak"
ansible-vault encrypt --vault-password-file "${VAULT_PW}" --output "${VAULT_FILE}" "${TMP}"

echo "Added ${KEY} to vault"

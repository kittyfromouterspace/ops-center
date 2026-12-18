#!/bin/bash
set -e

: "${INFRASTRUCTURE_PATH:=/app/infrastructure}"
: "${ANSIBLE_INVENTORY:=${INFRASTRUCTURE_PATH}/inventories/production/hosts.yml}"

export INFRASTRUCTURE_PATH
export ANSIBLE_INVENTORY

if [ -f "${INFRASTRUCTURE_PATH}/.vault-password" ]; then
    export ANSIBLE_VAULT_PASSWORD_FILE="${INFRASTRUCTURE_PATH}/.vault-password"
fi

if [ -d "/run/secrets" ]; then
    for secret_file in /run/secrets/*; do
        if [ -f "$secret_file" ]; then
            secret_name=$(basename "$secret_file")
            if [ "$secret_name" = "tarsnap_key" ]; then
                mkdir -p /app/secrets
                cp "$secret_file" /app/secrets/tarsnap.key
                chmod 600 /app/secrets/tarsnap.key
            else
                export "$secret_name"="$(cat "$secret_file")"
            fi
        fi
    done
fi

if [ -n "$SSH_PRIVATE_KEY" ]; then
    mkdir -p "$HOME/.ssh"
    echo "$SSH_PRIVATE_KEY" > "$HOME/.ssh/id_rsa"
    chmod 600 "$HOME/.ssh/id_rsa"
    unset SSH_PRIVATE_KEY
fi

if [ -n "$KNOWN_HOSTS" ]; then
    mkdir -p "$HOME/.ssh"
    echo "$KNOWN_HOSTS" > "$HOME/.ssh/known_hosts"
    chmod 644 "$HOME/.ssh/known_hosts"
fi

case "$1" in
    start)
        exec /app/bin/server
        ;;
    eval)
        shift
        exec /app/bin/ops_center eval "$@"
        ;;
    rpc)
        shift
        exec /app/bin/ops_center rpc "$@"
        ;;
    ansible)
        shift
        cd "$INFRASTRUCTURE_PATH"
        exec ansible "$@"
        ;;
    ansible-playbook)
        shift
        cd "$INFRASTRUCTURE_PATH"
        exec ansible-playbook "$@"
        ;;
    backup)
        shift
        exec /app/bin/ops_center eval "OpsCenter.Infrastructure.BackupManager.perform_backup(\"$1\")"
        ;;
    backup-list)
        shift
        exec /app/bin/ops_center eval "OpsCenter.Infrastructure.BackupManager.list_backups() |> IO.inspect()"
        ;;
    restore)
        shift
        db_name="$1"
        archive="$2"
        exec /app/bin/ops_center eval "OpsCenter.Infrastructure.BackupManager.restore_database(\"$db_name\", \"$archive\", drop_existing: true)"
        ;;
    tarsnap)
        shift
        exec tarsnap "$@"
        ;;
    shell|bash)
        shift
        exec "${@:-/bin/bash}"
        ;;
    *)
        exec /app/bin/ops_center "$@"
        ;;
esac

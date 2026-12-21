# Logs unreadable (ops center has no or a wrong select password)

**Symptom:** Alert `ops center cannot read logs on <server>`. Logs are still
collected, but `get_logs`, `get_vm_logs` and the log pages return nothing for
that host. The log tools say `LOGS UNREADABLE` and name the cause.

Since B-3079 every host runs VictoriaLogs as two units:

| Unit | Listen | Role |
|------|--------|------|
| `victorialogs-insert.service` | `fc_bridge_ip:9428` | Takes logs in. Select is disabled (`-select.disable`). |
| `victorialogs.service` | `fc_bridge_ip:9429` | The store. Select needs basic auth (user `ops_center`). |

ops center reads with `VICTORIALOGS_SELECT_PASSWORD`, which must equal the
vault's `vault_victorialogs_select_password`.

- **No password** (`cause: no_password`): ops center asks `:9428`, which
  answers 400 "requests to /select/* are disabled".
- **Wrong password** (`cause: wrong_password`): the store answers 401, for
  example after the vault value was rotated and ops center was not told.

## Fix

Run the `victorialogs` role from the inventory repo:

```
ansible-playbook playbooks/site.yml -t victorialogs
```

Its last task (B-5113) posts the vault's password to ops center at
`/api/internal/victorialogs/select-password` with the shared internal token.
ops center:

1. checks it against the store, and refuses a password the store rejects
   (the play then fails with `rejected_by_store`: the store runs with a
   different password than the vault holds; re-run the role so both match);
2. stores it encrypted as secret `ops_center/victorialogs_select_password`;
3. binds `VICTORIALOGS_SELECT_PASSWORD` on the `ops_center` project.

A new value changes the control plane's config, and the reconciler restarts
it once, one node at a time. The play reports `stored` or `unchanged`.

## Confirm

`get_logs(project: "ops_center", since: "15m")` returns lines, and the alert
resolves on its next evaluation.

## Notes

- Never paste the password into a chat, a ticket or plain config. The secret
  store and the vault are its only homes.
- A control plane started by Ansible, before adoption, reads the password from
  its env file (`ops-center.env.j2`); `prepare_control_plane/1` imports it into
  the same secret.

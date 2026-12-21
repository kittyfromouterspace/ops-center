# B-5113: deliver the VictoriaLogs select password to ops center

## Why

Since B-3079 every host runs VictoriaLogs as two listeners:

- `:9428` takes logs in, with select disabled (`-select.disable`);
- `:9429` is the store; reading needs basic auth with
  `vault_victorialogs_select_password`.

ops center reads through `:9429` only when `VICTORIALOGS_SELECT_PASSWORD` is
set. Nothing on the install path gives it that password: the env template
doesn't write it, `Release.Bootstrap` doesn't carry it, and the docs don't
mention it. On a new installation every log read fell back to `:9428` and got
"requests to /select/* are disabled". The error then blamed the query
("the LogsQL is invalid there"), and nothing alerted.

After adoption (B-5043) the control plane's env is rendered by the
reconciler, so writing the password into the Ansible env file is not enough.

## Design

### Delivery: Ansible posts it, ops center checks it and stores it

- New internal endpoint `POST /api/internal/victorialogs/select-password`,
  body `{"password": "…"}`.
  - The shared internal bearer only (`vault_internal_api_token`, which Ansible
    already uses for the host-admin roster). A capability grant (a VM's
    credential) is refused.
  - The response names the outcome only (`stored`, `unchanged`), never the
    value. Nothing logs the value.
- `OpsCenter.VictoriaLogs.SelectPassword.deliver/1`:
  1. **Verify** the password against the store: a cheap authenticated select
     on `:9429`. A password the store rejects is refused (422) and never
     stored, so a holder of the shared token cannot plant a wrong one.
  2. **Unchanged:** if the secret `ops_center/victorialogs_select_password`
     already holds it, change nothing (no config change, no restart).
  3. **Store:** otherwise write it with `Secret.set_secret` (Cloak) and make
     sure `VICTORIALOGS_SELECT_PASSWORD` on `ops_center` is bound to it
     (`via: :env_file`). That changes the config hash, and the reconciler
     restarts the control plane once to load it. A vault rotation is the same
     path.
- Ansible, `victorialogs` role: after the store is configured, one task
  (`run_once`, from the controller, `no_log: true`) posts the vault value.
  Skipped while bootstrapping (no ops center yet), like the host-admin roster.

### Before adoption

- `ops-center.env.j2` writes `VICTORIALOGS_SELECT_PASSWORD` from the vault, so
  a control plane started by Ansible reads logs from its first boot.
- `prepare_control_plane/1` imports it like the other control-plane secrets,
  into the same `ops_center/victorialogs_select_password`.

### Honest errors

`get_logs` / `get_vm_logs` report a 400 naming `select.disable` and a 401 from
the store as "ops center has no (or a wrong) VictoriaLogs select password",
with the fix, instead of "the LogsQL is invalid".

### Alert

A monitoring rule (`logs_unreadable`) fires when a probe query fails with
that cause, so the gap shows up without anyone asking for logs.

## Tests first

- `deliver/1`: refuses a password the store rejects (nothing written);
  stores and binds a new one; reports `unchanged` for the same value;
  replaces a rotated value; refuses a binding pointing elsewhere.
- The controller: shared bearer only; a grant is refused; no value echoed.
- `prepare_control_plane/1` imports `VICTORIALOGS_SELECT_PASSWORD`.
- Error wording for both causes.
- The alert rule.

## Verify on the installation

After the release: run the `victorialogs` role (`site.yml -t victorialogs`).
The control plane restarts once, and `get_logs` returns lines.

# Provisioning on installations that declare databases in Ansible

## Problem

`provision_project` (B-5108) creates the project's Postgres role, database,
extensions and PgBouncer entry over root SSH from the control-plane VM
(`SshProvisioner`). On an installation built with this repo's playbooks that
cannot work:

- `ssh_hardening` sets `PermitRootLogin no`, and nothing allows SSH from the
  VM bridge to a host;
- databases and roles are declared in Ansible (`postgresql_databases`,
  `postgresql_users`, `postgresql_extensions`; `create-databases.yml`);
- PgBouncer's database list is rebuilt from that declaration every 30 s, so
  an entry the provisioner adds is reverted.

The worker generated the app secrets, then failed at the first host step. The
reason was only broadcast over PubSub, so nothing could explain it later.

## Change

A new setting, `DATABASE_PROVISIONING` (`config :ops_center,
:database_provisioning`): `ansible` (default) or `ssh` (the old path, for a
legacy single host that allows it).

In `ansible` mode:

1. **Check first, generate nothing.** `provision_project` checks, through
   the control plane's own database connection, that the role `<slug>` and
   the database `<database_name>` owned by it exist, and that the secret
   `<slug>/db_password` is set. The secret must hold the same password as the
   Ansible vault; ops center never generates it in this mode, because a
   generated one could never match.
2. **Missing pieces → refuse with instructions.** The answer lists exactly
   what is missing and what to add: the `postgres.yml` entries (database,
   user with a vault variable, extensions), the playbook to run, and setting
   the `db_password` secret to the same value in the UI. No secret is
   generated, no job is queued.
3. **All present → the worker** creates the other app secrets
   (SECRET_KEY_BASE, TOKEN_SIGNING_SECRET, CLOAK_KEY, RELEASE_COOKIE) and the
   DB_PASSWORD binding, allocates the network id and VM IP, and marks the
   project provisioned. It runs no host step. It repeats the check, because
   the UI enqueues the job directly.

In both modes the failure reason is persisted:

4. **`Project.provisioning_error`** (new column): set on a refusal or a worker
   failure, cleared on success, returned by `get_project_by_slug`.

## Tests (first)

- Mode setting: default `ansible`; `ssh` keeps the SSH path.
- Check: missing role / database / wrong owner / missing secret each named.
- `provision_project` in ansible mode: refuses with the instructions, no
  secret and no job created, reason persisted.
- Worker in ansible mode: with everything present, provisions without SSH;
  never generates DB_PASSWORD; clears the error.
- Worker failure persists the reason.

## Not in scope

Creating databases from the control plane on such installations (through the
host agent instead of SSH). That is a separate, larger change.

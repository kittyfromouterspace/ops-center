# Plan: fresh-fleet onboarding fixes

Branch: `fix/fresh-fleet-onboarding`. Goal: the documented bring-up order
works on brand-new hosts (Debian 13 root-on-ZFS, 2 compute + 1 voter) with
no prior OpsCenter, no Tarsnap account and no Postmark token.

## Phase 1: host preparation
1. Lockout safety: `ssh_hardening` refuses to run with an empty
   `admin_ssh_keys`; `host_admins` can be skipped while no OpsCenter exists.
2. Postgres vars come from the operator's inventory; no hard path to
   `inventories/production/group_vars/postgres.yml`.
3. `infrastructure/group_vars` no longer overrides the operator's inventory.
4. Debian 13: `software-properties-common` only on Ubuntu; the firecracker
   role enables `systemd-networkd`.
5. The HAProxy role creates the group it needs.
6. `create-databases.yml`: target defaults to the first compute host, the
   `ops_center` role is created, `build_agent_writer` is defined in the
   example inventory.
7. Tarsnap backups are off unless configured.

## Phase 2: first OpsCenter deploy
8. Host-agent role: musl library copy only for musl builds; `env.j2`
   renders every variable the agent reads.
9. `ops-center.env.j2` renders `FLEET_SERVERS`.
10. Mail is optional: no Postmark token means mail is disabled.
11. Release commands: create the first admin, register servers.
12. Public repo names, pinned to a tag, replace the old internal names at
    `main`.
13. No hard-coded `server4`/`server1` defaults.

## Verification
- Failing test first for every Elixir change.
- `lint_ansible`, `firewall_check` and `ansible-playbook --syntax-check` on
  the touched playbooks; full quality gate before merge.
- The bring-up order runs on the new fleet.

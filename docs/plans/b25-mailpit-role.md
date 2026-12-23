# B-25: Mailpit host service (test-mail catcher for guests)

## Why

Test sites need somewhere to send mail that never reaches a real inbox. An install that still has its old mail catcher outside the fleet can't reach it once guests move onto the fleet. The platform has no mail catcher of its own.

## Shape (opt-in, off by default)

- **Role `mailpit`** (new): one Mailpit container (podman quadlet, image pinned by tag and index digest) on `mailpit_host` (default: the first compute host).
  - Persistent database under `/var/lib/mailpit`.
  - Retention 1000 messages / 7 days.
  - Any SMTP credentials are accepted, so apps configured with a username/password work unchanged.
  - SMTP binds the Mailpit host's bridge gateway on a direct port (`mailpit_direct_smtp_port`, 1026). The web UI and API bind **loopback only** (`127.0.0.1:8025`).
- **HAProxy TCP frontend on every compute host** (`/etc/haproxy/services.d/mailpit.cfg`, reassembled through fusebox like Redis). Guests always dial their **local** bridge gateway `:1025`, and the frontend forwards to the Mailpit host's direct port (locally, or over wg0).
- **nftables** (only when `nftables_mailpit_enabled`):
  - `:1025` from the local guest bridge;
  - the direct port only from compute hosts' WireGuard addresses;
  - the UI port is never opened (loopback).
  - The example inventory leaves it off, so the declared flow matrix and the example render are unchanged.
- **Retirement**: `mailpit_enabled: false` stops the container and removes the unit and the frontend; the data directory is kept (Redis pattern).
- **Name for guests** (optional, inventory): `unbound_internal_hosts: {"mailpit.internal": "{{ fc_bridge_ip }}"}` answers each host's own gateway.
- **UI access**: an SSH tunnel to the Mailpit host. A public hostname or an SSO mount is follow-up work: an edge mount needs the add-on to sign users in through OpsCenter's OAuth, and Mailpit has only basic auth.

## Tests (first)

- `test/infrastructure/mailpit_role_test.exs`, static role checks:
  - pinned image with digest;
  - retention flags;
  - SMTP on the bridge direct port, UI on loopback;
  - quadlet host network;
  - the HAProxy frontend binds the local gateway `:1025` and targets the Mailpit host's direct port;
  - retirement removes unit and frontend, keeps data;
  - `site.yml` has the play with tag `mailpit`.
- `test/ops_center/firewall/check_test.exs`, the rendered Mailpit rules against a matrix extension:
  - a guest reaches `:1025` but not the direct port or `:8025`;
  - a compute host reaches the direct port;
  - the internet reaches none of them.
- `test/infrastructure/nftables_mailpit_test.exs`, a static template check: the block is guarded by `nftables_mailpit_enabled` and opens exactly those ports to exactly those sources.

Docs: `docs/infrastructure.md` host-services table.

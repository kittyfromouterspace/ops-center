# B-39: per-host grants for host routes, then retire the shared bearer

## Problem

Every host and VM can call `/api/internal` with the one shared
`INTERNAL_API_TOKEN`. `GrantRouteScope` (B-3266) refuses grants on every
host route (`:deny`), so a host has no credential of its own. The shared
bearer can't be withdrawn until each host has one.

## This change (core)

1. **Register a host grant from its hash.**
   `CapabilityGrants.register_host_observation(server_name, sha256_hex)` seats
   one active `:host_observation` grant per server (subject `host:<server>`),
   with capability `:host_report`.
   - OpsCenter never sees the plaintext. The operator keeps it in the
     deployment's secret store (Ansible vault), and the host role delivers it.
   - Registering the same hash again changes nothing. A different hash
     re-keys the seat in place, so the old token stops working.
   - The hash must be 64 lowercase hex characters, and the server must be
     registered.
   - Admin MCP tool `register_host_grant` (FleetControl), plus
     `OpsCenter.Release.register_host_grant/2` for installs without MCP.
2. **Route scope for host grants** (`GrantRouteScope`):
   - Bound to the grant's own server (`{:host_server, param}`):
     - `host_facts` (`server_name` in the body);
     - `watched_units/:server_name`;
     - `network-pools/:project_slug/:server_name`;
     - `artifacts/inventory` (`host` in the body).
   - Any host grant (`{:grant_types, [:host_observation]}`): security events,
     probe results, generic telemetry, backup status, host-admins.
   - Deployment callbacks (`append_log`, `update_status`, `push_telemetry`):
     the build worker's grant or a host grant.
   - Heartbeat: `HeartbeatController` accepts a host grant for any project,
     but only with `server_name` equal to the grant's server. Fusebox's pump
     posts every local VM's heartbeat.
   - Not open to host grants: `victorialogs/select-password` (an operator
     lookup) and everything else that is denied today.
3. **Find the remaining shared-bearer callers.** `VerifyInternalToken` logs a
   shared-bearer use once per (route, caller IP, clock hour):
   `internal shared bearer used route=… ip=…`. No token material.
4. **Switch it off.** With `INTERNAL_API_SHARED_BEARER=refuse`
   (`:internal_api_shared_bearer`), the shared bearer gets 401 and only
   grants work. The default stays `allow`.

## Later (not this PR)

- host (fusebox): send `OPS_CENTER_HOST_GRANT` when set, else the shared
  bearer.
- Ansible host role: deliver the per-host plaintext from the vault, keyed
  by `inventory_hostname`, and mirror it into OpsCenter's vault per the
  service-secrets rule.
- Owner rollout: register the hashes, run the host role, watch the
  shared-bearer log until it's quiet, then set `refuse`.

## Tests (first, failing)

- `register_host_observation/2`:
  - registers;
  - same hash → same grant;
  - new hash → the old token no longer verifies;
  - bad hash or unknown server is refused.
- `GrantRouteScope`, with a host grant for server4:
  - host_facts for server4 → accepted, for server5 → 403 (`server_mismatch`);
  - watched_units likewise;
  - artifacts/inventory with `host` likewise;
  - security events → accepted;
  - select-password → 403.
- Heartbeat with a host grant: own server, any project → accepted; another
  server → refused.
- VerifyInternalToken:
  - the shared bearer is logged once per route/IP/hour (two calls, one line);
  - with refuse set, the shared bearer gets 401 and a grant still works.

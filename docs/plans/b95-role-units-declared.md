# B-95: units installed by shipped roles are declared

## Problem

`undeclared_unit` is permanently active on a correctly installed fleet for
`mariadb.service`, `redis.service`, `mailpit.service`, `epmd.service` and
`systemd-timesyncd.service`. The rule's own contract is that the steady state
is clean, so each of these is a missing declaration, not a finding.

## Mechanism

ManagedService rows come only from the static lists in `OpsCenter.Release`
(seeded at the end of `migrate/0`). Each row has a host selector resolved
against the fleet declaration. Nothing ties "a role installs a unit" to "a row
exists":

| Unit | Installed by | Why no row |
| --- | --- | --- |
| `mariadb.service`, `redis.service` | roles `mariadb`, `redis` (quadlet) | roles added after the registry, no row written |
| `redis-sentinel.service` | role `redis`, three-member topology | same |
| `mailpit.service` | role `mailpit` (quadlet, off by default, one host) | same |
| `systemd-timesyncd.service` | Debian default | base list names `chrony` only |
| `epmd.service` | distro Erlang, installed by role `common` on every BEAM host | row limited to build hosts and db voters |

## Change

Host selectors (in `OpsCenter.Release`):

- `:mariadb`, `:redis`: the server names the control plane already
  administers (`config :ops_center, :mariadb_hosts` / `:redis_hosts`).
  Provisioning needs these anyway, so the declaration follows from existing
  configuration and an install that turned the role off gets no row and no
  false down-alert.
- `{:capability, name}`: the fleet-declaration servers that list the
  capability. Used for services the control plane holds no endpoint for.
- `:any`: every host (`hosts: []`), for a row that needs its own reason text.

Rows:

| Row | Kind | Hosts | Criticality |
| --- | --- | --- | --- |
| `mariadb.service` | host unit | `:mariadb` | high |
| `redis.service` | host unit | `:redis` | high |
| `redis-sentinel.service` | host unit | capability `redis_sentinel` | normal |
| `mailpit.service` | host unit | capability `mailpit` | low |
| `systemd-timesyncd.service` | ignored (base OS) | any | low |
| `epmd.service` | ignored | any (was: build hosts, db voters) | low |

Declaring the SQL and Redis units as host units also puts them on the hosts'
watch-list, so `ManagedServiceDown` covers them from now on.

Guard against the next omission: a test lists every quadlet container template
under `infrastructure/roles` and fails when its unit has no row.

## Install side (not part of this change)

- An install that runs Mailpit adds `"mailpit"` to that server's
  `capabilities` in its fleet declaration (and `"redis_sentinel"` where
  Sentinel runs). Documented in `docs/infrastructure.md`.
- The rows appear with the release that carries this (seed runs in `migrate`).

## Out of scope

- The listening ports of the same services in the host agent's
  expected-listener set (host agent repository, own ticket).
- `opscenter-dbcheck.service` (three-member topology only): needs the same
  treatment once a fleet runs it; noted on the ticket.

## Tests (written first)

`test/ops_center/managed_service_seed_test.exs`: rows and hosts for each new
selector, epmd and timesyncd on any host, no SQL/Redis row without configured
hosts, and the quadlet coverage test.

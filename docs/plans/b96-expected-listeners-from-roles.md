# B-96: expected listeners follow from the enabled host services

## Problem

`host_new_listener` (security category) raises and resolves on every compute
host of a correctly installed fleet, for listeners that shipped roles create
(the Redis frontend, the Mailpit UI, ...).

## Mechanism

The host agent compares each LISTEN port with a compile-time list of the
standard stack's ports plus the extras in `FUSEBOX_EXPECTED_LISTENER_PORTS`.

| Gap | Effect |
| --- | --- |
| The SQL, Redis and Mailpit roles add listeners that are not in the list | permanent finding on every host that runs them |
| The `fusebox` role never writes `FUSEBOX_EXPECTED_LISTENER_PORTS` | an inventory cannot extend the set |
| Hint and runbook name `host_expected_listening_ports` (role `falco`), which this scan does not read | following the runbook changes nothing |

## Change

The `fusebox` role computes the set from the same inventory variables that
enable the services, per host, and writes it to the agent's env file:

| Service enabled on the host | Ports |
| --- | --- |
| SQL (`mariadb_enabled`, compute hosts) | frontend, container, group replication |
| Redis (`redis_enabled`, compute hosts) | frontend, container, Sentinel |
| SQL or Redis | the primary-check helper |
| Mailpit (`mailpit_enabled`) | SMTP frontend on every compute host; direct SMTP and UI on `mailpit_host` |
| any | `fusebox_expected_listener_ports_extra` (install-defined, default empty) |

A host that does not run a service does not accept its port. Port numbers come
from the roles' own variables, with the roles' defaults as fallback.

The dead `host_expected_listening_ports` variable is removed; hint and runbook
point at `fusebox_expected_listener_ports_extra`.

The compile-time list in the host agent stays as it is: it holds the ports of
services every host of the stack runs.

## Tests (written first)

`test/infrastructure/fusebox_expected_listeners_test.exs`: renders the template
block with jinja2 for a compute host with SQL and Redis, the Mailpit host, a
non-Mailpit compute host, a build host, and with services turned off; checks
the hint and runbook no longer name the dead variable.

## Install side (not part of this change)

Run the `fusebox` tag per host after the release that carries this, then
confirm the env line and that the alert stays resolved.

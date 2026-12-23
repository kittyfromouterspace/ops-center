# B-5198: AppArmor haproxy profile covers the read-replica proxy

The `haproxy` profile (roles/apparmor, B-2720, complain mode) attaches to
`/usr/sbin/haproxy`, which also runs `pg-replica-proxy.service`
(roles/pg_replica_proxy). Its external health check is not in the profile,
so complain mode logs every check, and enforce mode would mark every replica
DOWN.

## Change (profile template only)

- The check runs under the haproxy profile (`ix`). HAProxy sets
  no_new_privs, so the kernel refuses a transition to a child profile:
  - `/usr/local/bin/pg-replica-check` (`#!/bin/sh`) and
    `/usr/local/bin/patroni-quorum-leader` (`#!/usr/bin/python3 -I`), each
    `rix`;
  - `/bin/sh`, `/usr/bin/sh`, `/usr/bin/dash` and `/usr/bin/python3*`, `ix`;
  - `include <abstractions/python>` for the stdlib, plus the
    `dist-packages` directory listing seen in the logs. HTTP to the Patroni
    voters is already allowed (`network inet stream`).
- The replica proxy's runtime files: `/run/pg-replica-proxy.pid` and
  `/run/pg-replica-proxy.sock`.
- HAProxy start-up reads seen in the logs: transparent_hugepage,
  `/sys/devices/system/node/`, and `/dev/shm/haproxy_startup_logs_*`.

Not here: Ansible's `validate: haproxy -c -f %s` reading `~/.ansible/tmp`
(needs `dac_read_search`). That is a deploy-time check, handled separately
before enforce.

## Tests first

`test/ops_center/infrastructure/apparmor_haproxy_profile_test.exs` renders the
template:
- the rules above are present, both modes render, and nothing is `ux`/`Ux`/`Cx`/`px`;
- parity: the profile's exec paths equal the replica proxy config's
  `external-check command`, the check script's `exec` target, and the
  interpreters in both shebangs. A rename then fails the test rather than
  breaking enforce mode.

## Verify on an install

Run the haproxy play (profile reload). After that, there should be no
`apparmor="ALLOWED"` lines for pg-replica-check or patroni-quorum-leader, and
the replica backends should stay UP.

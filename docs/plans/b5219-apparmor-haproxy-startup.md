# B-5219: AppArmor haproxy profile, start-up and deploy paths

## Problem

The `haproxy` profile (roles/apparmor, complain mode) attaches to
`/usr/sbin/haproxy`, which runs the main HAProxy, the read-replica proxy and
Ansible's `haproxy -c` validation. Its steady state is clean since B-5198, but
starts, reloads and deploys still log `apparmor="ALLOWED"` lines. Under enforce,
two of these would stop HAProxy:

| Access | When | Under enforce |
| --- | --- | --- |
| Unix socket bind: `<sock>.<pid>.tmp` is created (mknod, chmod), the old socket is hard-linked to `<sock>.<pid>.bak`, then the tmp is renamed over `<sock>` | the replica proxy's stats socket on each start, `/run/haproxy-master.sock` on each main reload, `/run/haproxy.sock` on a cold start | the bind fails: HAProxy does not start or reload |
| `haproxy -c -f ~ops/.ansible/tmp/ansible-tmp-*/.source.cfg`, as root, in a 0700 directory owned by `ops` (needs `dac_read_search`) | each deploy that changes a validated HAProxy config | the validate fails, so the deploy fails |
| `/sys/devices/virtual/dmi/id/{board_name,board_vendor,product_family,product_name,sys_vendor}` read | each start | denied (HAProxy reads them only for its build/host info) |

VictoriaLogs on an install over 7 days held 115 such lines, all on 2026-12-23
(restarts at 11:45, 12:16 and 13:38/13:40 UTC, plus Ansible runs). The main stats
socket is not among them: the master passes its listeners to new workers, so it
is only re-bound on a cold start.

## Change

In `usr.sbin.haproxy.j2`:

- For each unix socket the confined instances bind (the main stats socket from
  `haproxy_stats_socket`, which is under `/var/run`, a symlink AppArmor resolves
  to `/run`; Debian's master CLI socket `-S /run/haproxy-master.sock`; the
  replica proxy's `/run/pg-replica-proxy.sock`), add `<sock>{,.*} rwkl`. That
  covers the socket, its tmp and bak siblings, and the hard link.
- `/sys/devices/virtual/dmi/id/* r`.
- Ansible validate: `@{HOME}/.ansible/tmp/ansible-tmp-*/.source* r` and
  `capability dac_read_search`. The capability only bypasses DAC read checks;
  the profile's path rules still decide what HAProxy may read. The alternative,
  validating with an unconfined copy of the binary, would mean the check no
  longer exercises the real binary under its real profile.

## Tests (first)

`apparmor_haproxy_profile_test.exs`:

- Every `stats socket` path in the role templates that the profile confines
  (the haproxy default `haproxy_stats_socket`, pg-replica-proxy,
  build_host_proxy), with `/var/run` resolved to `/run`, plus the master socket,
  has a `<path>{,.*} rwkl` rule.
- The DMI rule.
- Every role task that validates with `haproxy -c` is covered: the ansible tmp
  rule and `capability dac_read_search`.

## Rollout

Core infrastructure only. After the release: `--tags apparmor` one host at a
time, then restart pg-replica-proxy once and run a validating play. Expect no
haproxy-profile ALLOWED lines. Enforce mode stays a separate decision.

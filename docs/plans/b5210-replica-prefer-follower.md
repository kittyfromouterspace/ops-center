# B-5210: pg-replica-proxy prefers a replica over the leader

## Problem

`pg-replica-proxy` has one backend, `pg_replica`. Members in the proxy host's
site are normal servers, members elsewhere are `backup`. HAProxy round-robins
over the normal servers that are UP, and the confirmed leader is one of them.

Where each compute host is its own site, the leader's host has exactly one
normal server, the leader. All of that host's ReplicaRepo connections land on
the leader, while a healthy streaming replica in the other site sits idle as a
backup. On an install with two compute hosts, read offload (B-5196) then works
on one host only. Where a site holds several members, the leader still takes
its round-robin share of reads.

## Change

A new role variable, `pg_replica_proxy_prefer_replica`:

| Value | Behaviour |
| --- | --- |
| `off` (default) | Unchanged: the rendered config is the same as today. |
| `in_site` | A second backend, `pg_replica_followers`, lists the in-site members with the replica-only check. The frontend uses it while it has a server UP; otherwise `pg_replica` as today. |
| `any_site` | As `in_site`, plus cross-site members as `backup` in `pg_replica_followers`, so a cross-site replica is used before the in-site leader. For installs whose sites share a fast network. |

The frontend rule is
`use_backend pg_replica_followers if { nbsrv(pg_replica_followers) gt 0 }`,
with `default_backend pg_replica`.

### Replica-only health check

`patroni-quorum-leader --member-ok HOST --max-lag N --replica-only ...` exits 0
only for a member that the majority lists as a streaming replica within the lag
bound, without `noloadbalance`. The confirmed leader exits 1. With no majority
verdict it falls back to the member's own `GET /replica?lag=N`, Patroni's
replica-only endpoint (the plain check falls back to `/read-only`, which the
leader passes).

HAProxy's `external-check command` takes no arguments, so the followers backend
uses a second script, `/usr/local/bin/pg-replica-check-follower`. It is the
same as `pg-replica-check` plus `--replica-only`. The AppArmor profile gains a
`rix` rule for it (the B-5198 parity test enforces this).

### Failover

On failover the promoted replica fails the replica-only check after
`fall 2` x `inter 3s`. `on-marked-down shutdown-sessions` closes its follower
sessions, and the clients reconnect: to another follower if one is UP, else to
`pg_replica`, whose check still admits the new leader.

### Cost

Each member is checked by both backends, so the voter fan-out per proxy
doubles: 2 checks x 3 members every 3 s, each asking every voter. This is small
next to Patroni's own traffic, and it only happens when the option is on.

## Tests (first)

- `patroni_quorum_parity_test.exs`: `--replica-only` refuses the leader, admits
  a healthy replica, refuses a lagging or `noloadbalance` one, and falls back to
  the member's own answer with no majority.
- New `pg_replica_proxy_template_test.exs`: renders the config and check scripts
  with jinja2 for a two-site inventory in all three modes. Checks that `off`
  equals the template's current output, the followers backend and its server
  flags, the `use_backend` rule, and that the follower script passes
  `--replica-only`.
- `apparmor_haproxy_profile_test.exs`: the follower script is covered by an
  `ix` rule (the existing parity check extends to the new external-check
  command).

## Rollout

Core infrastructure only. An install opts in by setting
`pg_replica_proxy_prefer_replica: any_site` (or `in_site`) in its inventory
and running the `pg-replica-proxy` and `apparmor` tags. AppArmor goes first, so
the new script is allowed before the proxy calls it.

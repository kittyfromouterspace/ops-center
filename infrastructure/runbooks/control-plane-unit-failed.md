# control-plane-unit-failed

A **host** systemd unit is failed or stopped, as reported by the `host_facts`
`services` section (fusebox posts it every 60s).

This is the upstream cause, not the user-visible symptom. If tenants are also
down you will see `HAProxyDown` / `AllReplicasDown` alongside it — fix this one
first.

## Why this rule exists (B-698)

server6's `haproxy.service` exited `226/NAMESPACE` on 2026-07-16 and stayed
`failed` for a **week**. Every VM on that host lost its control-plane path — the
`ops_center_tls` `:443` hairpin the VMs reach via an `/etc/hosts` pin lives in
that proxy — so `OpsCenter.Runtime.Secrets.bootstrap!()` got `:econnrefused` and the
apps sat in a heart crash-loop. Nothing alerted, because:

- `HAProxyDown` keys off the **external** public-endpoint prober, and a build
  host serves no public domain — structurally blind.
- An orphaned `pg-replica-proxy.service` still held `:6433`, so DB-reachability
  probes from inside the VMs passed while `:443` was gone.
- The fusebox host pump reported `health: ok` — that is kernel liveness, not
  service liveness.

## "CONTROL-PLANE HAIRPIN DOWN"

This variant means fusebox probed `https://<fc-bridge-ip>/health` on the host and
got no usable answer. **Every VM on that host has lost its path to OpsCenter** —
secrets bootstrap will fail and apps will heart-crash-loop. Treat it as the most
urgent form of this alert, even if every unit reads `active`: haproxy can be
active with the frontend unbound or every backend down.

```sh
ssh -p 22 root@<host>
ss -lnt | grep ':443'                       # is the frontend bound to the fc-bridge IP?
curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: ops-center.example.com' https://<fc-bridge-ip>/health
echo 'show stat' | nc -U /run/haproxy/admin.sock | grep ops_center_edge
```

`answered: false` in the alert metadata = nothing responded (frontend down).
`answered: true` with a 5xx = HAProxy is up but no backend served it — check the
`ops_center_edge` backend servers (server4/server5 :443) and the WireGuard path.

`edge_healthy: nil` means the host reported no probe at all (an older fusebox);
that is UNKNOWN, not broken, and never alerts.

## Triage

```sh
ssh -p 22 root@<host>
systemctl status <unit> --no-pager -l
journalctl -u <unit> -n 50 --no-pager
```

Check the alert metadata: `failed_units` is the union of systemd-failed units and
any watched control-plane unit that is loaded but not `active` (a stopped or
masked unit reads `inactive`, not `failed`). `unit_states` carries each watched
unit's `ActiveState`.

### haproxy

The config is usually fine — validate it independently before suspecting it:

```sh
haproxy -c -f /etc/haproxy/haproxy.cfg   # expect RC=0
```

If it validates, the failure was the unit's own (a transient like
`226/NAMESPACE`). Recover:

```sh
systemctl reset-failed haproxy
systemctl start haproxy
```

Then confirm the control-plane hairpin is actually back — a listener on some
port is not enough, it must be `:443` on the fc-bridge IP:

```sh
ss -lnt | grep ':443'                    # expect the fc-bridge IP
fusebox-ctl ssh <a-vm-on-this-host> 'wget -q -T8 -O /dev/null https://ops-center.example.com/health && echo OK'
```

Note `pg-replica-proxy.service` is a **separate** unit on `:6433`. It running
tells you nothing about `haproxy.service`.

**Start-limit lockout.** Before B-698 the unit shipped `Restart=always` with
`RestartSec=100ms` and `StartLimitBurst=5` over 10s, so five fast failures burned
the budget in half a second and systemd gave up permanently. The fix sets
`StartLimitIntervalSec=0` + `RestartSec=5s` in both `roles/haproxy` and
`roles/build_host_proxy`. Verify it is in place:

```sh
systemctl show haproxy -p StartLimitIntervalUSec -p RestartUSec
# want: StartLimitIntervalUSec=0   RestartUSec=5s
```

If it is missing, re-apply from `infrastructure/`:

```sh
ansible-playbook playbooks/site.yml --limit <host> --tags haproxy --check --diff
```

Check the diff first: if `haproxy.cfg` itself is drifted the apply will restart
the proxy, which on a compute host is a live-traffic event — do that
deliberately (B-624).

### fusebox

Losing fusebox stops VM management and the heartbeat pump for the whole host, so
replicas there will look stale. `systemctl status fusebox`, then
`journalctl -u fusebox`. Beware the B-336 self-build failure mode.

### pgbouncer / patroni

See `host-services.md` and `database-backups.md`. On a build host PgBouncer
forwards to the local `build_host_proxy` haproxy (`127.0.0.1:6543`), so a dead
haproxy also breaks the DB path — fix haproxy first.

## After recovery

Confirm the alert clears on the next `host_facts` post (≤60s) and that any VMs
wedged during the outage actually recovered. A VM whose app never bootstrapped
may still be in a heart crash-loop on a dead boot token — check
`app_last_heartbeat_at`, not `health` (see `app-heartbeat-stale.md`).

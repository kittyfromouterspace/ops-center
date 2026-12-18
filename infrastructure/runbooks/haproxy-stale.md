# HAProxy Stale

**Alert:** The `swap_wait_haproxy` phase is stuck for >60 seconds — either the
Fusebox `haproxy_converge` RPC is failing, or (B-977) the converge is returning
`:ok` while the target host's HAProxy is **not** serving the new VM's address.

## Impact

The swap cannot advance. The new VM is running but HAProxy still points
at the old backend. If the swap gate were not in place, reaping the old
VM would cause a total outage for this project (HAProxy → stale IP →
backend DOWN).

**This alert firing is the system working.** The old VM is still serving.
The failure mode to fear is the opposite one — the gate passing while the edge
never moved, which is what happened on 2026-08-07 (17 min of 50% 503s on
`ops-center.example.com` plus a whole-host `recreate_app_dead` cascade). B-977 made
the gate verify against the live HAProxy runtime, so that now surfaces here
instead of releasing the reaper.

## Check

1. Check the stuck swap attempt in the DB:
   ```sql
   SELECT * FROM swap_attempts
   WHERE ended_at IS NULL AND phase = 'swap_wait_haproxy';
   ```

2. Read the reconciler's own verdict — it names exactly what it saw:
   ```
   Actuators.Fusebox swap_haproxy_converge UNVERIFIED project=… server=… reason=…
   ```
   * `{:haproxy_not_serving_new_address, %{expected: …, observed: [{label, addr, state}]}}`
     — the converge reported success but the backend holds a different address
     (or the right address is not UP). Compare `expected` against `observed`.
   * `{:haproxy_unreadable, reason}` — the runtime socket could not be read on
     that host. Not a pass: fix the socket, do not assume.
   * `{:vm_ip_unknown, reason}` — fusebox cannot say what IP the target VM has.

3. Read HAProxy truth directly on the affected host — **the runtime, not the
   config file.** `/etc/haproxy/haproxy.cfg` is routinely stale on this fleet
   while the runtime carries the current addresses:
   ```
   echo "show servers state be_<slug>" | nc -U /run/haproxy/admin.sock
   ```

4. Check Fusebox logs for HAProxy reload errors:
   ```
   journalctl -u fusebox -n 50 | grep -i haproxy
   ```
   Note that `Fusebox.HAProxy.register_service/1` returns `:ok` **without
   touching HAProxy at all** when the on-disk snippet is byte-identical — so an
   absent "Registering HAProxy service" line means the converge decided there
   was nothing to do, not that it failed.

3. Verify the Fusebox ControlPlane GenServer is running:
   ```
   rpc:call('fusebox@...', erlang, whereis, [Fusebox.ControlPlane]).
   ```

## Fix

1. If the Fusebox node is unreachable, check VXLAN/WireGuard connectivity:
   ```
   ping <fusebox_ip>
   ```

2. Restart the Fusebox ControlPlane on the affected server:
   ```
   Supervisor.restart_child(Fusebox.Supervisor, Fusebox.ControlPlane)
   ```

3. If the RPC succeeds but HAProxy still won't reload:
   - Check HAProxy config syntax on the Fusebox node
   - Check `/var/log/haproxy.log` for errors
   - Restart HAProxy: `systemctl restart haproxy`

4. Once the cause is resolved, the next reconciler tick should retry and
   advance the swap automatically.

## Escalation

If the Fusebox `haproxy_converge` endpoint itself has a bug, contact
the Fusebox team. The operator can manually advance the swap phase via
the `/drift` escape hatch if Fusebox is healthy but the endpoint is
misbehaving.

**Last resort — disabling the B-977 verification.** If the verifier itself is
judged to be misfiring (e.g. it cannot read a host whose edge is demonstrably
correct) it can be reverted to the pre-B-977 "advance on the converge RPC's own
`:ok`" behaviour at runtime, no deploy:

```elixir
Application.put_env(:ops_center, :swap_haproxy_verify_mode, :observe)
```

Or `SWAP_HAPROXY_VERIFY_MODE=observe` in the project env for a persistent
change. Do this with your eyes open: in `:observe` the gate stops protecting
`swap_reap_old`, which is the exact configuration that produced the 2026-08-07
outage. Prefer pausing the project (`ProjectIntent.paused = true`) while you
diagnose.

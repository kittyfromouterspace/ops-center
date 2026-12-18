# VictoriaLogs down (log pipeline dropping on a host)

**Symptom:** Alert `VictoriaLogs not listening on :9428 on <server> — log
ingestion is dropping`. The host is reachable (fusebox RPC works) but
nothing is bound to `:9428`. Fusebox and the VMs forwarding through it log
`%Req.TransportError{reason: :econnrefused}` to VictoriaLogs roughly once a
minute, and their log lines are dropped.

This is the 2026-06-08 class: VictoriaLogs on server2 was down for hours
during the disk-saturation incident (likely OOM-killed under load) and
**nothing alerted** — the gap was only noticed by chance during triage, and
it cost us the in-VM app logs exactly when we needed them. The rule is the
log-pipeline equivalent of `FalcoSilent` (the watcher needs a watcher).

Since B-3079 each host runs two units: `victorialogs-insert.service` on
`fc_bridge_ip:9428` (insert-only frontend every guest ships to) and
`victorialogs.service` on `fc_bridge_ip:9429` (the store, basic auth, the only
select API). The rule RPCs each fusebox node and counts listeners on both
ports; reachable + zero listeners = fire. A `:9428` finding means ingest is
dropping; a `server:9429` finding means the store is down — the frontend
cannot deliver, and every `get_logs` read for that host fails. A node that's unreachable over RPC does **not** fire this
(that's `FuseboxPeerUnreachable`).

## Triage

1. **Confirm on the host** (SSH to the affected server):
   ```
   systemctl status victorialogs victorialogs-insert
   ss -ltnp 'sport = :9428 or sport = :9429'
   journalctl -u victorialogs -u victorialogs-insert --since "1 hour ago" | tail -50
   ```
   Zero listeners + an inactive/failed unit confirms the alert.

2. **Why it's down:**
   - **OOM-kill under load** (the 2026-06-08 cause): `journalctl -k | grep
     -i "killed process.*victoria"` or `systemctl status` showing
     `Result: oom-kill` / signal 9. VictoriaLogs competing for RAM during a
     load spike. Restarting brings it back; if recurrent, cap its memory or
     give the control-plane slice headroom (B-100).
   - **Disk full** on the VictoriaLogs data dir → it can't write and exits.
     `df -h` the data volume.
   - **Crash on a bad index/segment** → the journal shows the panic.

3. **Restore:**
   ```
   systemctl restart victorialogs          # the store first
   systemctl restart victorialogs-insert   # then the frontend
   ss -ltnp 'sport = :9428 or sport = :9429'    # confirm both listen again
   ```
   The fusebox `econnrefused` warnings stop within a minute, and the rule
   clears.

## Decision: the dropped window

VictoriaLogs ingestion is **best-effort** — fusebox's shipper has a bounded
buffer and drops on overflow (by design; the PeriodicScanner and the
control-plane DB are the durable signals, not logs). The log lines dropped
while VictoriaLogs was down are **gone**; there is no replay. That is
acceptable for forensic/observability logs — do not attempt recovery, just
restore the service and note the gap window in any incident write-up.

## Notes

- Reproducible config for VictoriaLogs' bind/limits lives in the Ansible
  `victorialogs`/log-stack role; if you change the memory cap or bind
  address, update it there (never hand-edit the unit).
- Related: B-043 (internal listener bindings — VictoriaLogs → fc_bridge_ip),
  B-100 (control-plane resource isolation), FalcoSilent (S8, the precedent).
  Ships in `:shadow` until 2026-06-15, then `:notify`.

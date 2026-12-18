# External monitor (server3 witness prober)

**Symptom:** Public-endpoint reachability on `/monitoring` looks wrong, or the
external probe feed has gone silent (SLI A / `haproxy_backend_stale` reverted to
the in-cluster hairpin view).

## What it is

A lean prober on the `server3` witness (`203.0.113.13`, WireGuard
`10.80.3.1`) that probes the fleet's public domains from **genuinely outside
the mesh** and reports results back to ops_center via the public HAProxy edge
(`POST https://ops-center.example.com/api/internal/probe-results` — the same
internal-API path the in-VM apps use; the WG `:4012` DNAT is not admitted from
the witness source). It is the authoritative vantage for public
reachability (B-118); the in-cluster `OpsCenter.Monitoring.PublicEndpointProbe`
only sees the host's own edge (hairpin) and **defers** to the external feed
while it is fresh (≤ 3 min). When server3 goes silent the in-cluster probe
resumes as best-effort fallback.

- **Role:** `infrastructure/roles/external_monitor/` (rendered by
  `playbooks/sentinel.yml`).
- **On host:** `/usr/local/sbin/external-monitor` (POSIX sh + curl),
  `/etc/external-monitor/{external-monitor.env,domains.tsv}`, driven by
  `external-monitor.timer` (every 60s).
- **Domain list:** sourced from `group_vars/all.yml` `projects` at render time.
  Apex zones (`external_monitor_skip_domains`), `mta-sts.*` and `_*` records are
  excluded — they are not HTTPS endpoints (probing them drove false
  `haproxy_backend_stale`; see B-131).

## Likely Causes

- **Feed silent:** timer disabled/failed, or server3 can't reach the public
  edge (`ops-center.example.com` DNS/HAProxy down, or server3 lost internet).
- **All endpoints reported down:** a genuine fleet-wide edge/TLS/DNS outage —
  OR an expired `INTERNAL_API_TOKEN` (results post but are rejected → no
  ingestion, the in-cluster fallback re-engages after 3 min).
- **One domain wrong:** that domain's DNS/cert/HAProxy backend, not the prober.

## Diagnostic Commands

```sh
# On server3 (ssh -p 22 root@203.0.113.13):
systemctl status external-monitor.timer
systemctl list-timers external-monitor.timer
journalctl -u external-monitor.service -n 50 --no-pager

# Run it once by hand and watch the probe + POST:
sh -x /usr/local/sbin/external-monitor /etc/external-monitor/external-monitor.env

# Confirm the report path (public edge — same path the in-VM apps use):
curl -sS -o /dev/null -w '%{http_code}\n' -m 10 \
  -H "Authorization: Bearer $(grep INTERNAL_API_TOKEN /etc/external-monitor/external-monitor.env | cut -d= -f2)" \
  -H 'Content-Type: application/json' -d '{"results":[]}' \
  https://ops-center.example.com/api/internal/probe-results   # expect 200 {"status":"ok","ingested":0}
```

```sql
-- On the Patroni leader (currently server2 — verify with `patronictl list`):
-- the freshest external rows should be seconds old and out-number internal ones.
SELECT domain, vantage, outcome, status_code, probed_at
FROM public_endpoint_status
WHERE probed_at > now() - interval '5 minutes'
ORDER BY probed_at DESC LIMIT 20;
```

## Remediation (least destructive first)

1. **Restart the timer:** `systemctl restart external-monitor.timer` (re-runs in
   ≤60s). Confirm a fresh `external` row lands.
2. **wg0 down:** `systemctl restart wg-quick@wg0` on server3; confirm
   `wg show` lists the two core peers and `ping 10.80.1.1` works.
3. **Token rotated:** re-render the env file — `ansible-playbook -i
   inventories/witness/hosts.yml playbooks/sentinel.yml --tags external_monitor`
   (or full `sentinel.yml`) so `vault_internal_api_token` is refreshed.
4. **Domain list stale** (a project's domain changed): re-run the playbook to
   re-render `domains.tsv`.
5. **Genuine external outage:** all domains `error` from outside is real — the
   public edge is down. Cross-check from another external host, then follow
   `haproxy-down.md` / `all-replicas-down.md`.

## Escalation

If the feed is healthy but a domain is reported down while it answers from a
third external client, the issue is that domain's edge (HAProxy backend, TLS,
DNS) — see `haproxy-backend-stale.md` and `haproxy-down.md`. If server3 itself
is unreachable, the witness host needs the hosting provider-console recovery (it is SSH 22
only; see `patroni-witness.md`).

## Out-of-band deadman page

The same prober carries the deadman (B-118 crux): it pages the operator
**directly via Discord**, bypassing ops_center, when server3 can reach **neither
core node** AND there is independent evidence of a real outage —
**all public endpoints down**, or **no Patroni leader** (GET `/leader` returns
200 on neither `10.80.{1,2}.1:8008`). Both signals are required (the
`cluster_unreachable` gate plus one of the two) so a transient WireGuard blip to
the report endpoint alone does not page. Discord is independent of ops_center,
so the page survives a total in-cluster outage.

- **Webhook:** `DEADMAN_WEBHOOK` in the env file (the admin `#alerts` channel,
  `vault_discord_webhook_url`). Empty ⇒ deadman disabled (prober still runs).
- **Sustained + dedup:** fires only after `DEADMAN_MIN_CYCLES` (2) consecutive
  cycles; re-pages no more than every `DEADMAN_REPAGE_SEC` (1800 s) while down;
  sends one `✅ [DEADMAN OK]` on recovery. State in
  `/var/lib/external-monitor/{deadman.count,deadman.paged_at}`.

```sh
# Inspect deadman state on server3:
cat /var/lib/external-monitor/deadman.count /var/lib/external-monitor/deadman.paged_at
# Test the page path without an outage (sends a real Discord message — warn #ops first):
curl -sS -m 10 -H 'Content-Type: application/json' \
  -d '{"content":"[TEST] external-monitor deadman path"}' \
  "$(grep DEADMAN_WEBHOOK /etc/external-monitor/external-monitor.env | cut -d= -f2-)"
```

A deadman page means **investigate the core pair directly** — the in-cluster
monitor is itself impaired. Start with `all-replicas-down.md`,
`patroni-leader-absent.md`, and `haproxy-down.md`. Do not wait for ops_center to
tell you more; it may be down.

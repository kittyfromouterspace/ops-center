# Converger Action Failing

**Symptom:** a converger in `:authoritative` mode found a divergence, tried to
heal it, and the attempt failed (`converge_outcome` = `error`) or did not take
(`verify_failed`). The divergence is still open.

This rule exists because the repair being broken looks, from the outside,
exactly like a repair that is working: the converger is enabled and the
divergence is "being handled". **B-2525:** `PatroniMember` ran authoritative
from 2026-07 and failed on every attempt with `sudo: a password is required`.
On 2026-11-07 it found server5 absent from the Patroni DCS, failed, and the
cluster ran 3 h on two voters until a human restarted Patroni by hand.

## Read the finding first

The message carries the converger, the divergence, how long it has been open,
and the error text. The error usually names the cause outright:

| error text | cause | fix |
|---|---|---|
| `sudo: a password is required` | fusebox has no NOPASSWD grant for that verb | add the exact `systemctl <verb> <unit>` line to `infrastructure/roles/fusebox/templates/sudoers.j2`; apply the fusebox role |
| `:nodedown` / `{:badrpc, …}` | ops_center cannot reach that host's fusebox node | check fusebox on the host (`systemctl status fusebox`), WireGuard |
| `{:rejoin_timeout, …}` / `{:still_absent, …}` | the action ran but did not fix it | the divergence needs a human; see the converger's own runbook below |
| `{:service_not_allowed, …}` | the unit is not in `Fusebox.Systemd.@allowed_services` | fusebox repo change |

## Steps

1. **Fix the divergence by hand now.** The converger will not get there on its
   own. Per converger:
   - `patroni_member`: `systemctl restart patroni` on the named host; if it
     then logs `requested WAL segment … has already been removed`, run
     `patronictl -c /etc/patroni/patroni.yml reinit ops_infra <member> --force`
     on the leader. See [patroni-member-unhealthy.md](patroni-member-unhealthy.md).
   - `managed_unit`: restart the named unit on the named host.
   - others: `/drift` shows the payload; the converger module's moduledoc says
     what its action is.
2. **Fix the repair** using the table above, so the next occurrence heals itself.
3. **Verify** the converger's next attempt succeeds. Its rows are visible in
   `/drift` (`converge_outcome` should read `ok`), and the finding resolves once
   the divergence clears.

```bash
# What the convergers last attempted (ops_center DB, read-only):
#   mcp: run_project_query project=ops_center
select converger, divergence_key, mode, first_seen_at, converge_attempted_at,
       converge_outcome, left(converge_error, 200)
from converger_divergences
where converge_outcome in ('error', 'verify_failed')
order by first_seen_at;
```

## Severity

- **warning** as soon as a failed attempt is recorded;
- **critical** once the divergence has been open more than 30 minutes, which is
  past any converger's rate limit, so a retry has also failed.

Rows whose `last_seen_at` is more than 10 minutes old are ignored: that means
the recorder itself stopped, which has its own alerts.

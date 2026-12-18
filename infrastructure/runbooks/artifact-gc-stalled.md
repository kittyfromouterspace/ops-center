# ArtifactGc stalled (artifacts stuck `:gc_eligible`, disk grows unbounded)

**Symptom:** Alert `N artifact(s) stuck :gc_eligible past 2× the GC grace
window (oldest Xd) — ArtifactGc is not deleting (B-112 canary)`.

`OpsCenter.Jobs.ArtifactGc` runs hourly in two phases: mark `:ready` →
`:gc_eligible` (older than the 7-day keep window + not referenced by any
intent), then **delete** rows whose `gc_eligible_at` is older than the 24h
grace window (remove the file on every server, then destroy the row). This
rule fires when rows sit `:gc_eligible` past **2× grace (48h)** — they
should have been deleted on the next hourly tick after one grace window, so
a sustained backlog means the **delete phase is wedged**, not just slow.

This is the canary for the 2026-06-07 disk-saturation incident, where GC
"completed" green every hour while deleting nothing (a fusebox
artifact-scanner key bug perpetually refreshed `build_artifacts.updated_at`,
and the grace gate read that column). 332 rows piled up at `:gc_eligible`
and the artifact stores grew to 381/615 GB, taxing the Patroni leader's
disk. The only prior signal was store size — which nothing alerted on.
B-112 fixed the bug *and* added this rule so a recurrence is loud in a day,
not weeks.

## Triage

1. **Confirm the backlog and its age** (on the Patroni leader):
   ```sql
   SELECT count(*),
          min(coalesce(gc_eligible_at, inserted_at)) AS oldest
   FROM build_artifacts WHERE status = 'gc_eligible';
   ```
   And per project:
   ```sql
   SELECT p.slug, count(*)
   FROM build_artifacts a JOIN projects p ON p.id = a.project_id
   WHERE a.status = 'gc_eligible' GROUP BY 1 ORDER BY 2 DESC;
   ```

2. **Why the delete phase defers** — grep the OpsCenter log:
   ```
   ArtifactGc deferring row artifact_hash=… failures=…
   ```
   The delete removes the file on **every** `Server` row before destroying
   the DB row (B-110). It defers (keeps the row `:gc_eligible`) if any
   server's `rm` RPC fails. Common causes:
   - **A fusebox node unreachable / Erlang RPC down** (`:node_unreachable`,
     `{:rpc, :nodedown}`) — the same cross-node-RPC failure that wedges
     distribution and bare-metal deploys. Check the fusebox cluster:
     `fusebox-ctl eval "Node.list()"` on each host; verify WireGuard
     (`wg show`) and that each fusebox sees its peer. Restoring RPC lets
     the next GC tick complete.
   - **No `Server` rows readable** (`no_known_servers`) — GC refuses a
     vacuous delete (B-110). Check the `servers` table.
   - **`build_artifacts.updated_at` churn** (the original bug class):
     confirm the fusebox `ArtifactScanner` isn't re-touching rows — its
     inventory POST should be a no-op when on-disk truth matches. The
     grace gate keys on `gc_eligible_at` (set-once), not `updated_at`, so
     churn alone no longer wedges GC — but churn still signals a scanner
     problem worth fixing.

3. **Disk headroom** while triaging:
   ```
   du -sh /var/lib/firecracker/artifacts/
   ```
   If the store is dangerously full and GC can't complete, the manual
   recovery is to delete `:gc_eligible` files that are not any project's
   `desired_version` *or* any replica's `observed_version` — paced, on the
   node that has the file. (This is what the 2026-06-07 operator GC did;
   see the incident write-up for the exact RPC.)

## Resolution

- Fix the underlying defer cause (almost always cross-node RPC / a peer
  down). Once `rm` succeeds on every server, the next hourly `ArtifactGc`
  run destroys the backlog automatically — no manual DB surgery needed.
- The alert clears when the stuck-past-2×-grace count returns to 0.

## Notes

- The grace window is `ArtifactGc.@grace_window_seconds` (24h); this rule's
  threshold is 2× that (48h). If GC's cadence/window changes, update both.
- Related: B-112 (the GC bug + this rule), B-110 (rm targets all servers),
  fusebox `ArtifactScanner` (`present_artifacts` inventory). Ships in
  `:shadow` until 2026-06-15, then `:notify`.

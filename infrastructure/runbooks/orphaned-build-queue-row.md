# Runbook: Orphaned Build Queue Row

**Symptom:** `OpsCenter.Jobs.OrphanedQueueRowDetector` logs a warning with
`invariant_violation=orphaned_build_queue_rows`. A `build_queue` row is
in terminal state (`:done` or `:failed`) with an `artifact_hash` set, but
no matching `BuildArtifact` row exists in the database.

**Impact:** `PromoteIntentOnReadyArtifact` never fired for this artifact,
so `ProjectIntent.desired_version` is still pinned to the prior hash.
New builds for that project will proceed normally on the next push, but
the orphaned build was silently dropped. No live traffic impact.

**Root cause (reference):** First observed 2026-05-08. Build agent retried
`mark_build_done` but `register/1` dropped silently during a transient
OpsCenter unreachability window. Fixed in build_agent commit `2163f15`
(retry-everywhere), but other causes are possible (DB trigger errors,
race in `PromoteIntentOnReadyArtifact`, malformed POST).

---

## Diagnosis

```sql
-- Find the orphaned rows
SELECT bq.id, bq.project_id, bq.artifact_hash, bq.status, bq.inserted_at
FROM build_queue bq
WHERE bq.status IN ('done', 'failed')
  AND bq.artifact_hash IS NOT NULL
  AND NOT EXISTS (
    SELECT 1 FROM build_artifacts ba
    WHERE ba.project_id = bq.project_id
      AND ba.artifact_hash = bq.artifact_hash
  )
ORDER BY bq.inserted_at DESC;
```

```sql
-- Check if the artifact file exists (look up project slug first)
SELECT p.slug FROM projects p WHERE p.id = '<project_id>';
-- Then on the relevant server:
-- ls /var/lib/firecracker/artifacts/<slug>/<hash>.ext4
```

---

## Recovery option A: Re-queue the build

If the artifact file does NOT exist on disk (the build genuinely failed
to produce output), re-trigger the build:

1. Push an empty commit to the project's repo, or
2. Via the OpsCenter UI: navigate to the project page and use
   "Trigger rebuild" (if available), or
3. Delete the orphaned `build_queue` row so the next push creates a
   fresh queue entry:

```sql
DELETE FROM build_queue WHERE id = '<id>';
```

---

## Recovery option B: Register the existing artifact

If the artifact file IS present on disk (build succeeded but registration
dropped), manually register it:

```elixir
# In an OpsCenter remote console (iex -S mix on the ops_center VM):
project = OpsCenter.Domain.Project |> Ash.Query.filter(slug == "my-project") |> Ash.read_one!(authorize?: false)

{:ok, _} = OpsCenter.Domain.BuildArtifact
  |> Ash.Changeset.for_create(:register, %{
    project_id: project.id,
    artifact_hash: "<hash>",
    status: :ready,
    present_on_servers: ["server1"]  # whichever servers have the file
  }, authorize?: false)
  |> Ash.create(authorize?: false)

# Then promote the intent manually if needed:
OpsCenter.ControlPlane.SyncIntent.sync_for_project(project.id)
```

---

## Prevention

- The build_agent now retries all artifact API calls (commit `2163f15`).
- `OrphanedQueueRowDetector` runs daily and alerts when this invariant
  is violated, regardless of cause.
- Long-term: B-022 (direct PostgreSQL writes from build_agent) would
  make this invariant schema-enforced rather than detection-based.

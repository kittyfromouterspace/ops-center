# In-place restart failed in migrate (ApplyMigrateFailed, B-8)

A config change restarted a project's VM in place (`apply_config`). The host
stopped the old app, ran `bin/migrate`, and the migrate (or the start before
the daemon) failed. Since B-5146 a failed migrate stops the start, so **the
app on that placement is down**.

The reconciler retries at about 15 s, 30 s and 60 s after a failure. A
transient cause (a short database outage, a lock timeout) heals there and the
alert clears with the next successful `apply_config`. After the third retry
the normal cadence (about 5 minutes) resumes.

## Read first

- The alert message: it carries the tail of the error, credentials masked.
- `get_logs(project: "<slug>", server: "<server>")` for the full migrate output.
- `deployment_status` for the project: other replicas still serving?

## Common causes

1. **Schema error in a migration** (duplicate relation, missing column, bad
   data for a new constraint). It keeps failing. Fix the migration in the app
   repo and deploy; or revert the change that triggered the config apply.
2. **Database unreachable or read-only** (a failover in progress, the pooler
   down). Check the cluster's status; the retries usually catch it.
3. **Lock timeout** (a long transaction holds a table the migration alters).
   Find and end the blocking transaction; the next retry runs the migration.

Nothing here needs a host edit: once the cause is fixed, the next retry (or
the next deploy) starts the app.

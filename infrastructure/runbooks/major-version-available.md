# Major Version Available

**Symptom:** A control-plane package has a newer MAJOR version in the archive.
Nothing is broken; nothing has changed on the host.

## The policy this enforces

**Minors roll automatically; majors never do.**

A Postgres major is a migration with a downtime window and a rollback plan, not
a package upgrade. On this fleet specifically it also carries two traps that
have already cost outages:

* **B-230** — `pg_upgrade` mints a NEW system identifier, which Patroni rejects
  against the DCS `initialize` key. Single-node FIRST is a data-safety
  invariant, not a preference.
* **B-146/B-166** — server3 runs a different glibc, so its collations differ.
  REINDEX before any emergency promotion or the indexes are silently wrong.

Apt never crosses that boundary on its own and needs no blacklist entry: a new
major arrives as a NEW package (`postgresql-18`), never as an upgrade of
`postgresql-17`. That is why `common_unattended_blacklist` is empty.

## But the opposite failure is also real

A version pinned "for safety" and never revisited goes stale in silence. Falco
sat on 0.43.1 while 0.44.1 shipped — on the security tool whose job is noticing
anomalies — because a pin removed the question instead of answering it (B-1071
unpinned it).

So this alert exists to make sure the choice is **made**, not forgotten. Staying
on the current major is a perfectly good answer. Not knowing is not.

## Diagnostic Commands

```bash
# What the scan reported
cat /var/lib/fusebox/package-status.json | grep -A3 major_available

# The running server's major — the ONLY reliable source on this fleet.
# NOT `psql --version` (that is the client; server7 has an 18 client and no
# server). NOT `pg_lsclusters` (empty fleet-wide — Patroni owns the data dir
# outside postgresql-common's registry).
ps -eo cmd | grep -oE '/usr/lib/postgresql/[0-9]+/bin/postgres'

# What majors the archive offers
apt-cache search --names-only '^postgresql-[0-9]+$' | sort -V
```

## Remediation

There are exactly two correct outcomes, and both close the alert:

1. **Schedule the migration.** Order is not optional — see
   [`database-backups.md`](database-backups.md) for the restore path you want
   proven first, then: take a verified backup, upgrade the SINGLE node first
   (B-230), re-init the replicas rather than pg_upgrading them, REINDEX
   (B-146), and only then hand the leader back.
2. **Decide to stay**, and record why, with the `waive_advisory` MCP tool:
   `package_name` = the package (`postgresql`), `advisory_id` = `major-<newest>`
   (`major-18`), no `project_slug`, the reasoning in `reason`, and a `review_by`
   date (at most 180 days). The alert closes on the next tick and returns when
   the review date passes or a newer major appears. List decisions with
   `advisory_waivers`.

Do not acknowledge this alert without doing one of the two. It is a standing
decision row, deliberately — the same shape as `HostUpdatesPending`.

## Escalation

If the major in question is not Postgres, check what actually pinned it before
migrating: `apt-mark showhold`, `/etc/apt/preferences.d/`, and the role that
installs it. A hold with no comment explaining it is itself the finding.

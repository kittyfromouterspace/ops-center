# Runbook — `backup_archive_stale`

**Rule:** `OpsCenter.Monitoring.Rules.BackupArchiveStale` (B-840)
**Tier:** notify. Critical when an archive is genuinely stale, warning when we
cannot tell.

## What this is

The **offsite** end of the nightly backup: is there a recent Tarsnap archive?

`backup_stale` (B-821) answers a different question — *did each dump succeed*,
per database, as reported by `db-backup` about itself. A dump that succeeds
locally and then fails to upload leaves that rule green and nothing recoverable
offsite. This one closes that gap.

The two go blind for different reasons — B-821 if the reporting POST breaks,
this one if the host stops scanning — so **neither can mask the other**. That
independence is the reason for having both rather than one.

## Read the state before you act

The rule distinguishes three states and they need different responses.

### `Offsite backup stale: … has NO offsite archives at all`

A scan that **succeeded** and found zero archives. The worst case. Either the
key changed, the account is gone, or nothing has ever uploaded. Start with the
key:

```
tarsnap --keyfile /etc/tarsnap/tarsnap.key --cachedir /var/cache/tarsnap --list-archives -v
tarsnap --fsck            # if the cache and the server disagree
```

### `Offsite backup stale: … newest offsite archive is Nh old`

A real, readable answer that is too old. The upload half is failing while the
dump half may be fine.

```
systemctl status db-backup
journalctl -u db-backup -n 80
```

Look for the Tarsnap stage specifically. Two recurring causes:

* **Sequence-number error.** Two hosts sharing one key uploaded concurrently.
  `db_backup_tarsnap_leader_only` exists for this; server3 is the sole uploader
  and sets it false deliberately. `tarsnap --fsck` recovers.
* **The dump never produced a file to upload.** Then `backup_stale` is lit too —
  fix that first, this follows.

Re-run and confirm: `systemctl start db-backup`, then refresh the fact with
`systemctl start tarsnap-archive-scan`.

### `Offsite backup UNKNOWN: …`

**This does not mean the backups are bad.** It means we could not ask. Fix the
observer first — the archives may be perfectly fine.

| Message | What is wrong |
|---|---|
| `has never reported host facts` | The host is not running `host-facts-report.timer` (role `host_facts_reporter`), or is not in `servers` at all — the exact state server3 was in while its backups failed for two weeks (B-822). |
| `reports no readable archive timestamp` | `tarsnap-archive-scan` has never produced a cache, or wrote an unparseable date. |
| `archive list has been unreadable for Nh` | The scan is running and failing. The error text is in the alert. |

```
systemctl status tarsnap-archive-scan.timer host-facts-report.timer
systemctl start tarsnap-archive-scan && cat /var/lib/db-backup/archives.json
```

Note the deliberate asymmetry: a failed scan while the last known archive is
still **fresh** stays silent. One blip does not deserve an alert. It becomes an
alert once we have been unable to refresh for over 6h, because past that the
retained answer could be hiding a real gap.

## Where the data comes from

`tarsnap-archive-scan` (role `db_backup`) runs **hourly** on the archive host and
writes `/var/lib/db-backup/archives.json`. The host-facts reporter reads that
file and ships it; the rule reads columns and performs **no I/O**.

That split is deliberate: listing archives is a ~7 s network round trip (measured
on server3 with 19 archives), and the monitoring tick runs every minute. A
network call in `evaluate/0` is the shape B-447 exists to bound.

The scan **exits 0 even when it fails**, because recording what we know —
including that we could not refresh it — is its job, and it did it. A failed
scan is carried as the `error` field, not as a failed unit. Do not add
`tarsnap-archive-scan.service` to `host_facts_reporter_units`: it is a oneshot,
reads `inactive` between runs, and would report as permanently not-active.

A failed scan **retains** the previous `newest_name`/`newest_at`, so a blip can
never erase a known-good answer.

## Which hosts are expected to hold archives

Whichever have an `:external` `ManagedService` row with
`liveness.probe = "tarsnap_archive_age"` — today just `tarsnap-archives` on
server3. A host with no such row is never accused, because absence of a
declaration is absence of an expectation (B-820). Adding a second backup host is
a seed change (`OpsCenter.Release.seed_managed_services/0`), not a code change.

## Related

- `backup-stale.md` — the dump side (B-821). Check both; they answer different
  questions.
- `database-backups.md` — restore procedures, retention, Tarsnap key handling.
- `tls-certificate-expiring.md` — the other `:external` row from B-828.

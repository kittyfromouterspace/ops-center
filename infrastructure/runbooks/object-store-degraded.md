# Object Store Degraded

**Rule:** `OpsCenter.Monitoring.Rules.ObjectStoreDegraded` (B-2524)

**Symptom:** A project's object-storage bucket has failed three authenticated read-only probes in a row. Each failure is a 5xx, a timeout, a transport error, a read slower than 10 s, or (at warning severity) a 4xx. The finding names the bucket, region, HTTP status, latency, when the failure started, and whether the project's other buckets are healthy.

**Probe:** `OpsCenter.Jobs.ObjectStoreProbe` runs every minute from ops_center (not from the project VM). It sends one signed `GET <bucket>/?list-type=2&max-keys=1` per bucket. That's a ListObjectsV2, so nothing is ever written into a project bucket. Buckets come from any `OBJECT_STORE_BASE_URL` / `OBJECT_STORE_<X>_BASE_URL` in the project's config or secret bindings. Credentials come from `OBJECT_STORE_<X>_ACCESS_KEY` / `_SECRET_KEY`, falling back to the unprefixed pair.

## Background

On 2026-11-05 from ~20:14Z, every authenticated GET against example_app's DE bucket (`backups.s3.example.com`) returned `504 Gateway Timeout` after ~60 s. All lakehouse reads stopped. The region endpoint and the unauthenticated bucket root answered in milliseconds the whole time, the region-b bucket stayed healthy, and the hosting provider status page was green. Reads came back slow (5–15 s) at 11:49Z the next day and were healthy from 12:32Z. An unauthenticated or region-level check would have stayed green throughout; that's why this probe signs its request.

## Read the finding first

- **`class`**: `provider` (5xx, timeout, transport), `slow` (2xx over 10 s), or `auth` (4xx).
- **The other buckets** (in the message, and in `other_buckets` in the metadata):
  - **Other buckets healthy, one failing:** a fault in that provider backend or region. Not ours.
  - **Every bucket failing with 4xx:** our credentials or key policy (a rotated key, a revoked binding).
  - **Every bucket failing with timeouts:** check ops_center's own egress first (it is the client here).
- **`failing_since` / `last_ok_at`**: the edges of the outage, to the minute.

The latest sample for each bucket is a `HealthCheck` row with `probe_id` `object-store:<project>:<bucket>`:

```
# MCP
list_health_checks   # filter for probe_id starting object-store:
```

## Provider fault (5xx / timeout / slow on one region)

1. Confirm from outside ops_center. From any host, an authenticated read with the project's key (aws CLI or `mc`, with the keys from the project's bindings) against the failing bucket and a sibling bucket in another region. Compare:
   - the region endpoint, unauthenticated: `curl -s -o /dev/null -w '%{http_code} %{time_total}\n' https://s3.example.com/`;
   - the bucket root, unauthenticated (expect a fast 403);
   - the authenticated read (the one that fails).
2. Check the hosting provider status page. An incident may not be listed (it wasn't on 2026-11-05); open a support ticket with the bucket name, the region and `failing_since`.
3. Pause the project's heavy object-store lanes so they don't pile up retries or wedge on 60 s timeouts. For example_app, pause lakehouse rebuilds and coordinate with the `exampleapp` agent. Don't restart project VMs: that doesn't fix the provider and costs a swap.
4. The alert resolves once a probe succeeds (the counter resets to 0 on the first fast 2xx).

## Credentials (4xx)

1. `get_env` for the project and check the `OBJECT_STORE_*` bindings are active and point at the secret you expect.
2. A 403 on every bucket usually means a rotated or revoked key. A 403 on one bucket usually means the key's bucket policy. A 404 means the bucket name in the URL is wrong.
3. Fix the binding. The next probe (within a minute) reads the new value; no deploy needed.

## Probe not running

A row older than 10 minutes is ignored by the rule, so a stopped probe goes quiet rather than firing. If the rows stop advancing, check the `OpsCenter.Jobs.ObjectStoreProbe` cron in Oban and the ops_center logs for `ObjectStoreProbe:` lines.

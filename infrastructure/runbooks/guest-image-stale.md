# Guest Image Stale

**Symptom:** A running VM is serving a rootfs image that was baked a long time
ago. The VM is healthy, converged and heart-beating — and its guest userspace is
frozen at whatever the last deploy built.

## Why this exists

Every other update signal on this fleet describes the HOST.
`HostUpdatesPending` watches the host kernel and the distro's reboot marker;
`fleet-package-scan` watches host packages and services. **None of them describe
the layer the applications actually run in.**

Apps run in Firecracker VMs on Alpine images baked at deploy time. Nothing
refreshes a running VM's rootfs:

* `unattended-upgrades` is the HOST's apt. The guest has its own package set.
* `prebake-images.timer` (03:00 daily) builds NEW base images. A running VM
  keeps the image it booted.
* The VM's rootfs is recreated from the image on next start, so anything you
  change inside a running guest is discarded.

So a project's guest userspace only ever moves when that project deploys.

Measured on server5, 2026-09-06 — every one of these was `health: ok`:

| VM | image built | age |
|---|---|---|
| `third_app` (server4 AND server5) | 2026-07-27 | **41 days** |
| `blog` (both) | 2026-08-25 | 12 days |
| `build_agent` (server6) | 2026-08-30 | 7 days |
| `ops_center`, `coding_agent`, `other_app` | 2026-09-06 | current |

## Diagnostic Commands

The age comes from `BuildArtifact.build_finished_at` joined to the replica's
`observed_version` — **not** from the filesystem. See "Why not the filesystem"
below; it matters when you go looking.

```sql
-- Every running replica, oldest userspace first. This is exactly what the rule
-- reads.
SELECT p.slug, s.name AS server, r.placement_name,
       a.build_finished_at::date AS built,
       round(extract(epoch FROM (now() - a.build_finished_at))/86400) AS age_days
  FROM replica_states r
  JOIN projects        p ON p.id = r.project_id
  JOIN servers         s ON s.id = r.server_id
  JOIN build_artifacts a ON a.artifact_hash = r.observed_version
 WHERE p.deploy_strategy <> 'bare_metal'
 ORDER BY a.build_finished_at ASC;
```

A replica missing from that output is missing for one of three reasons, and the
rule stays silent for all three: no matching `build_artifacts` row (B-383
onboards post-hoc dependents without one), a NULL `build_finished_at`, or a
heartbeat older than 15 minutes (not running — that is `HostSilent`'s problem).

## Why not the filesystem

The first version of this rule asked Fusebox for the mtime of the image file each
VM booted. It was wrong in a way that failed *silently*, which is worth knowing
if you are tempted to reach for the on-disk view:

* `recovery.json` records the **source** image path, and on several hosts that
  file is gone — the VM runs from a per-instance `rootfs.ext4` copy and the
  source was reaped. Fusebox reported nothing for those VMs, so `build_agent` on
  server6 was simply invisible.
* The per-instance `rootfs.ext4` is created when the VM **starts**, so its mtime
  is the restart time, not the build time. Substituting it would make the oldest
  VMs look freshest every time they bounced.

So `ls -la /var/lib/firecracker/images/` answers a different question than the
one this alert asks. Use it to see what is on disk, not to judge staleness.

## Remediation

**Redeploy the project.** That is the whole fix — the build produces a fresh
image from the current Alpine base, and the reconciler swaps the VM onto it.

If there is no code change to ship, re-running the build against the same commit
is enough; the image is rebuilt regardless.

**The bounded action (B-1599):** an approved `rebuild_guest_image`
proposal (`tool_args: {project}`) queues a build of the commit the project
ALREADY runs through the normal build path; the new content-addressed
artifact is promoted and the reconciler swaps onto it. The SRE agent raises
these for stale images. It is refused for a pinned intent, a push or build
already in flight, `bare_metal` projects, and a project with no open
`guest_image_stale` alert.

Who approves it (policy decision 2026-11-03, `OpsCenter.Agent.ImageRebuildAuto`):

- **Approved by policy** when the project has live replicas on at least two
  servers. The swap rolls one replica at a time, so the project keeps serving.
- **A human approves** on the coding-agent service `/approvals` when the project is
  single-homed (e.g. `build_agent` on server7). It goes fully down for the
  swap, so approve it inside a window.
- To turn just this off, set `image_rebuild: false` in
  `config :ops_center, :agent_auto_approve` (a release change, no env var).
  The env route is `AGENT_AUTO_APPROVE_MODE=off`, which turns off every policy
  approval.

`deploy` (shipping new code) stays forbidden to agents.

By hand, a push to the project's default branch does the same thing.

**Do NOT** try to fix this from inside the guest:

```bash
# WRONG — discarded on next VM start, and gone the moment the reconciler
# recreates the rootfs from the image.
fusebox-ctl ssh <vm> 'apk upgrade'
```

**Do NOT** reboot the host. The host kernel and the guest userspace are
unrelated here; a host bounce restarts the VMs onto *the same images*.

## What this alert is not

It is not a health problem, and it is never a page. Nothing is down, and the
remedy is a scheduled deploy. Thresholds are 14 days warn / 30 days critical:
the nightly prebake means a fresher base is always available, so two weeks is
already well past "we could have had newer".

A VM whose image age cannot be determined is reported as nothing at all, not as
fresh — the same B-147 rule that governs every other fact on this fleet.

It also says nothing about `fusebox`, the fleet's only `bare_metal` project. It
runs on the host rather than in a guest, so its openssl is the host's openssl and
belongs to `HostUpdatesPending`. Its build age is a code-freshness question, not
a userspace-CVE one, and reporting both here would blunt both.

## Escalation

If a project cannot be redeployed (build broken, dependency unavailable), that
is the finding — the guest is pinned to an ageing userspace until the build path
is fixed. Raise it as build work rather than acknowledging this alert away.

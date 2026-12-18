# Vendor Artifact Stale

**Symptom:** An artifact the fleet installs by URL — not by dpkg, apk, Hex or npm — is behind upstream, or upstream has published a security advisory against it.

**Rule:** `OpsCenter.Monitoring.Rules.VendorArtifactStale` · **Tier:** notify · **Raised by:** `OpsCenter.Jobs.VendorArtifactCheck`

Nothing is broken at the moment this fires. It is owed work, and it stays lit
until the pin moves or the advisory is assessed.

## The layer this covers

`HostPackageScan` has dpkg. `GuestPackageScan` has apk. `DepPackageChecker` has
Hex and npm. None of them sees anything installed with `get_url`, `unarchive`,
`podman pull` or asdf — which is most of what actually serves traffic:

| Artifact | Delivery | Ansible variable |
|---|---|---|
| firecracker | `get_url` (GitHub release) | `firecracker_version` |
| meilisearch | podman image | `meilisearch_version` |
| victorialogs | `get_url` | `victorialogs_version` |
| tarsnap | `get_url` | `db_backup_tarsnap_version` |
| erlang / elixir / nodejs | asdf, on the build VM | `build_*_version` |
| asdf | `get_url` | `build_asdf_version` |

Until B-1483 the pin **was** the entire inventory: written once, compared to
nothing. On the day the job shipped, firecracker was 8 minors behind,
meilisearch 41, victorialogs 5, and firecracker had two published advisories
nothing had ever consulted.

## Two axes, and they are independent

The `axis` in the scope key (`vendor/<artifact>/<axis>`) says which question
fired:

* **`currency`** — a newer upstream release exists.
* **`advisory`** — upstream publishes a security advisory for this artifact.

Neither implies the other, and assuming it does gets both wrong. VictoriaLogs
is five minors behind with **zero** advisories. `python-pip` (B-1482) was the
inverse: current for its pocket, three USNs outstanding and unfixable without
Ubuntu Pro.

## An advisory is not automatically ours — check the range

**The job deliberately does not decide whether we are affected.** GitHub's
affected ranges are free text (`">=1.13.0, <= 1.14.3, 1.15.0"`), and parsing
them into a verdict would be a confident guess on a security question. The
finding carries the ranges; you decide.

The worked example is firecracker 1.8.0, which has two advisories and is
affected by neither in the way a headline count suggests:

```
GHSA-776c-mpj7-jm3r [high]   OOB write, virtio-pci
  affected >=1.13.0, <=1.14.3, 1.15.0     -> 1.8.0 PREDATES it. Not affected.

GHSA-36j2-f825-qvgc [medium] Jailer symlink host file overwrite
  affected < v1.13.1                      -> 1.8.0 IS in range.
```

## …and check the execution path

The second advisory above affects `jailer`, which ships in the same release as
`firecracker`. But Fusebox launches `firecracker` **directly**:

```bash
ssh -p 22 root@<host> 'pgrep -c -x jailer; pgrep -c -x firecracker'
# measured on server4, 2026-09-10:  0 jailer, 6 firecracker
```

So the vulnerable binary is on disk and has no callers. That is still worth
fixing — it is installed, and a future change could start invoking it — but it
is not a live exposure, and the finding's `in_execution_path` metadata says so.
Do not page on it.

## Diagnostic commands

```bash
# What the finding is about
# metadata: artifact, axis, declared_version, upstream_version, ansible_var,
#           in_execution_path, advisories[]

# What upstream actually says
gh api repos/<owner>/<repo>/releases/latest --jq '.tag_name'
gh api repos/<owner>/<repo>/security-advisories \
  --jq '.[] | "\(.ghsa_id) [\(.severity)] \(.summary)"'

# What the host actually runs (NOT what the pin claims — see below)
ssh -p 22 root@<host> '/usr/local/bin/firecracker --version'
ssh -p 22 root@<host> 'podman ps --format "{{.Image}}"'
```

## Remediation

### Currency

1. Read the changelog. These are not routine patch bumps — firecracker is 8
   minors behind and meilisearch 41, so both are staged upgrades with base-image
   rebuilds and a host roll behind them, not an edit-and-apply.
2. Bump the pin in `infrastructure/roles/<role>/defaults/main.yml`.
3. **Bump `declared_version` in `OpsCenter.Security.VendorArtifacts` to match.**
   `test/ops_center/security/vendor_artifacts_test.exs` parses the real Ansible
   YAML and fails the build if they disagree — deliberately, because a manifest
   that has drifted from the pin scans a version nothing runs.
4. Apply, then verify the installed version on a host rather than trusting the
   pin.

### Advisory

1. Compare the affected range to `declared_version`. If we predate the
   introduced version, we are not affected: record that with the `waive_advisory`
   MCP tool (`package_name` = the artifact name, e.g. `firecracker`; no
   `project_slug`; the range in the `reason`; `review_by` ≤ 180 days). The next
   `VendorArtifactCheck` stops counting it, and the alert resolves once nothing
   else is open. List waivers with `advisory_waivers`.
2. If in range, check `in_execution_path`. A binary with no callers is lower
   urgency than one under every guest. A binary with NO callers at all (jailer)
   is also a waiver, with that measurement as the reason.
3. If affected and in path, treat it as a currency bump with a deadline.

## `incomparable` is a real finding, not a parse failure

A finding saying *"cannot be compared to upstream — currency is UNKNOWN, not
current"* means the pin and the tag are not both semver-shaped. The standing
case is Elixir's `1.19.5-otp-28`: the `-otp-28` segment means something to asdf
and nothing to semver ordering, where it would sort as a **pre-release below**
`1.19.5` and report a perfectly current toolchain as behind.

Reporting it as unknown is the point. Resolve it by checking by hand, not by
loosening the comparison.

## What this does NOT cover

**Pin-versus-installed drift.** This job reports what the Ansible pin
*declares*, fleet-wide, not what each host actually has. If a host was
provisioned before a bump, or someone installed by hand, this will not see it.
The manifest test keeps the declaration honest against Ansible; nothing yet
keeps Ansible honest against the hosts. That needs a fusebox-side inventory and
is the obvious follow-up.

**Artifacts with no feed at all.** `tarsnap` has no machine-readable upstream —
it publishes to tarsnap.com only. It is declared in the manifest anyway and
logged on every run precisely so "nothing checks this" stays visible rather than
looking identical to "checked and clean". That confusion is the shape behind
B-1433, B-1479 and B-1482.

## If the job itself is failing

Like `HostPackageScan` and `FalcoCurrencyCheck`, it refuses to act on partial
data and will log rather than resolve when:

* an upstream release lookup fails → that artifact's **currency** finding is
  held, never resolved. A rate limit must never read as "we are current".
* an advisory lookup fails → that artifact's **advisory** finding is held.
* the two axes are held independently, so one failing does not clear the other.

Check the ops_center logs for `VendorArtifactCheck:` warnings. The most likely
cause is GitHub rate limiting — the job runs unauthenticated at ~20 calls
against a 60/hour budget. Set `config :ops_center, :github_api_token` to raise
it to 5000/hour; it is optional by design, since needing a credential to ask a
public question is how a check quietly stops running.

# B-36: request certificates for tenant domains

## Problem

A project onboarded through OpsCenter (not the Ansible inventory) never gets a
Let's Encrypt certificate for its main `domain`:

- The haproxy role's certbot loop covers only `projects` in the inventory, which
  normally holds just the control plane.
- In core, only the project domains API enqueues `IssueCertificate`.
  `provision_project` and saving `domain` or `domains` only update routing.

HAProxy then serves the default certificate for that name. Browsers and the
public probe fail with a hostname mismatch. `CertExpiryCheck` reads the served
certificate without checking its names, so it records the default certificate's
expiry against the tenant domain and nothing alerts.

## Change

1. `TlsProbe.check/2` also reports whether the served certificate covers the
   name (`:public_key.pkix_verify_hostname`, wildcards included). Pure helper
   `TlsProbe.covers?/2` for tests.
2. `CertExpiryCheck`: when the served certificate does not cover the name,
   record an error row (`not_after: nil`, "certificate does not cover <name>")
   instead of the other certificate's expiry, and enqueue `IssueCertificate`
   for that name. This also covers projects that are already provisioned.
3. `Project.update`: after a provisioned project's `domain` or `domains`
   change, or when it becomes provisioned, enqueue `IssueCertificate` for each
   new name, so a new site does not wait for the 6-hourly check.

`IssueCertificate` already waits for DNS (`dns_ready?`) before certbot, retries
for about six hours, and its unique window stops duplicates, so enqueueing
early or twice is safe. Wildcards and `_` names are skipped as before.

## Tests (first)

- `TlsProbe.covers?/2`: exact name, wildcard, other name.
- `CertExpiryCheck`: a mismatching certificate gives an error row and an
  enqueued `IssueCertificate`; a matching one gives neither.
- `Project.update`: changing `domain` on a provisioned project enqueues the new
  name; an unprovisioned project enqueues nothing; becoming provisioned
  enqueues `domain` and `domains`.

## Out of scope

- Removing certificates for names taken off a project (the domains API does
  that for its own names).
- The handbook's manual console step goes once this is released (mgmt repo).

## Review follow-up (after #117 merged)

`IssueCertificate.request/2`, shared by both callers, now also skips:

- names http-01 cannot validate: no dot, IP literals, and the suffixes
  `.internal .local .lan .localhost .test .invalid .example`. CertExpiryCheck
  probes internal names too and would otherwise request one every 6 h;
- internal-audience projects, and platform (`system`) projects, whose
  certificates the haproxy role issues from the inventory, so certbot never
  gets a second lineage for one name;
- names whose latest check found a covering certificate valid for more than 30
  days, so re-saving a project costs nothing.

The `tls_certificate_expiring` message for a name-mismatch row now says that the
name is served with another certificate and a certificate was requested.
`IssueCertificate` already records certbot's reason in the error row (a `text`
column), so a name stuck on http-01 shows why.

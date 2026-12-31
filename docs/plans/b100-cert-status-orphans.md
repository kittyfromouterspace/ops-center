# B-100: certificate status rows follow the served domains

## Problem

`tls_certificate_expiring` stayed active for nine days with "never been read
successfully (last attempt 242h ago)" for a name no project serves any more.
The growing "last attempt" age reads like a probe that stopped retrying.

## Mechanism

- `Jobs.CertExpiryCheck` (every 6 h) probes the domains every project
  declares and upserts one `CertificateStatus` row per domain. The probe keeps
  running; it simply no longer includes the old name.
- Nothing ever deletes a row. A domain that is changed or removed leaves its
  row behind with the last `checked_at`.
- The rule evaluates every row, so the orphan alerts for ever.

Separately, the rule skips reserved top-level names (they can never carry a
public certificate) but its list is shorter than the one certificate issuing
uses: `internal` and `lan` are missing.

## Change

1. `CertExpiryCheck` deletes the status rows of domains that are not in the
   served list any more. Guard: only when the list is not empty, because
   `list_domains/1` returns `[]` when it cannot read the intents, and a failed
   read must not wipe what we know.
2. `TlsCertificateExpiring.reserved_domain?/1` uses the same never-public
   suffix list as `IssueCertificate` (one list, exposed by `IssueCertificate`).

## Tests (written first)

- `test/ops_center/jobs/tenant_certificates_test.exs`: a row for a domain no
  project declares is removed by the next check, a served domain's row stays;
  with no served domains nothing is removed.
- `test/ops_center/monitoring/rules/tls_certificate_expiring_test.exs`: an
  unreadable `.internal` or `.lan` name raises no finding.

## After release (install side)

The stale row goes with the first check after the rollout (at most 6 h), and
the alert resolves on the following monitoring tick. No manual clearing.

defmodule OpsCenter.Security.OsvUbuntu do
  @moduledoc """
  B-1477: Ubuntu host advisories from OSV.dev, Canonical's own OSV export.

  ## Why this exists, when `UbuntuOval` already works

  B-1434 concluded that OSV has no data for 26.04 and built the OVAL parser on
  that basis. The conclusion was wrong, and the reason is worth keeping:

      openssl @ Ubuntu:24.04     -> 168 vulns
      openssl @ Ubuntu:26.04     -> 121 vulns
      openssl @ Ubuntu:resolute  ->   0 vulns
      openssl @ Ubuntu:noble     ->   0 vulns   <-- the control

  **OSV keys Ubuntu by release VERSION NUMBER, not codename.** The codename form
  returns zero for every release, including the one B-1434 believed worked, so
  comparing `Ubuntu:24.04` against `Ubuntu:resolute` changed two variables at
  once and read the difference as missing coverage.

  `database_specific.source` on each record points at
  `github.com/canonical/ubuntu-security-notices/osv/` — Canonical publishes this
  themselves. It is the same authority as the OVAL feed, over a client we
  already run for Hex, npm and Alpine.

  ## The trap this module exists to avoid

  OSV and the USN OVAL feed answer DIFFERENT QUESTIONS. Measured against
  a compute host's real 396-package inventory on 2026-09-09:

      USN OVAL          "is there a released fix I have not applied?"   ->  1 package
      OSV UBUNTU-CVE    "am I running a version with a known CVE?"      -> 87 packages

  The 86-package gap is the `deferred` / `needed` / `ignored` tail: real
  vulnerabilities with NO fix available for our release. Verified against
  Canonical's own page for CVE-2026-9375 (python-urllib3, resolute) — "no
  details about this issue or a fix for it as of 2026-08-17, marking as
  deferred" — whose OSV record correspondingly carries no `fixed` event.

  So a naive port of host scanning to OSV would raise **87 alerts per host
  instead of 1**, burying the one actionable finding under 86 unfixable ones.
  That is worse than the OVAL path, not better.

  The discriminator is machine-readable, in the record itself:

      # actionable — a fix exists
      "ranges": [{"events": [{"introduced": "0"}, {"fixed": "...+esm3"}]}]

      # exposure — no fix published for this release
      "ranges": [{"events": [{"introduced": "0"}]}]

  This module therefore returns the two sets SEPARATELY. `:actionable` is the
  patch queue and carries the same shape `UbuntuOval` produces, so
  `HostPackageScan.findings_for/3` consumes it unchanged. `:exposure` is a
  posture number — recorded, never raised per-package.

  ## Pocket

  `ecosystem_specific.availability` states Pro-only availability directly
  ("Available with Ubuntu Pro: ..."), which is a better signal than the
  `esm-apps/<codename>` distro suffix the OVAL parser infers. Both are checked;
  either one marks the advisory `:esm_apps`.

  ## Severity

  Canonical's own priority rides in the `severity` array as
  `%{"type" => "Ubuntu", "score" => "medium"}`, alongside CVSS v3/v4 VECTORS
  (not numeric scores). Rather than implement a CVSS calculator to recover a
  number the OVAL feed happened to publish, this maps Canonical's priority —
  which is a curated judgement about how Ubuntu ships the package, and is the
  better input for the alert band. The vectors are preserved in metadata.

  ## Fails closed

  Every network or shape failure returns `{:error, reason}` rather than a
  partial list. The caller must hold existing alerts on an error, never resolve
  them — an advisory source we could not read says nothing about whether the
  hosts are patched (B-1426, B-1430, B-1434).
  """

  alias OpsCenter.Security.OsvDistro

  @typedoc "See `OpsCenter.Security.OsvDistro`."
  @type advisory :: OsvDistro.advisory()

  @doc "Advisories for Ubuntu `version_id` (\"26.04\"). Delegates to `OsvDistro`."
  @spec advisories(String.t(), %{String.t() => String.t()}) :: {:ok, map()} | {:error, term()}
  def advisories(version_id, packages) when is_binary(version_id) and is_map(packages),
    do: OsvDistro.advisories(release(version_id), packages)

  @doc "Pure classifier for Ubuntu `version_id`. Delegates to `OsvDistro.classify/4`."
  def classify(version_id, packages, hits, records), do: OsvDistro.classify(release(version_id), packages, hits, records)

  defp release(version_id), do: %{"name" => "ubuntu", "version_id" => version_id}
end

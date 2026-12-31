defmodule OpsCenter.Monitoring.Rules.VendorArtifactStale do
  @moduledoc """
  B-1483: **an artifact we install by URL is behind upstream, or carries a
  published advisory.**

  ## The layer between the package managers

  `HostPackageScan` has dpkg, `GuestPackageScan` has apk, `DepPackageChecker`
  has Hex and npm. Firecracker, Meilisearch, VictoriaLogs, Tarsnap and
  the asdf-installed Erlang/Elixir/Node toolchain are in none of them: they
  arrive by `get_url`, `unarchive`, `podman pull` or asdf, and until B-1483 the
  Ansible pin was the whole inventory — written once and compared to nothing.

  Measured the day this shipped: firecracker 8 minors behind, meilisearch 41,
  victorialogs 5. Not one of those was visible anywhere.

  `FalcoCurrencyCheck` already proved the shape on one artifact (B-1444). This
  is the same shape over a declaration, so the tenth artifact costs a manifest
  entry instead of a new job.

  ## Two findings, one rule, deliberately

  Scoped per `vendor/<artifact>/<axis>` where axis is `currency` or `advisory`.
  They are different work — a bump versus an assessment — and one being clear
  says nothing about the other. VictoriaLogs is the proof: five minors behind
  with zero advisories. `python-pip` was the inverse (B-1482): current for its
  pocket, three USNs outstanding.

  ## Severity reflects the rating and the execution path

  A currency finding is `:info`: a bump to schedule. An advisory finding carries
  the rating of the worst advisory confirmed to affect the pin (B-101; see
  `VendorArtifactCheck.advisory_severity/2`), because by the time it is raised
  the patched, out-of-range and waived advisories are already gone.

  `VendorArtifacts` records `in_execution_path?`, and it changes what a finding
  means. Firecracker's `jailer` is affected by GHSA-36j2-f825-qvgc, but Fusebox
  invokes `firecracker` directly — 0 jailer processes on a compute host — so the
  vulnerable binary has no callers. Still reported, because it is installed and
  a future change could start invoking it, but as `:info` whatever its rating:
  what it is, rather than a live exposure.

  ## Notify, and it will stay lit

  Like `MajorVersionAvailable`, `HostUpdatesPending` and `FalcoStale`, this is a
  standing decision to schedule, not an event to page on. Bumping Firecracker
  means reading a changelog, rebuilding base images and rolling hosts — a
  maintenance-window action.

  ## Ownership

  `VendorArtifactCheck` raises these and resolves them, so the monitoring tick
  never resolves them by absence. That is the B-1071 trap `HostVulnerable`
  documents, and the one B-1482 showed still has teeth: there, a *consumer*
  turned "no data" into "nothing to report" and hid 75 pending upgrades.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :gap, action: nil, note: "Pin bump PR is agent work, Ansible apply human (B-1600)."}

  @impl true
  def runbook_path, do: "vendor-artifact-stale.md"

  @impl true
  def route, do: :notify

  # Not shadowed. Volume is bounded by ten artifacts against upstream release
  # cadence, and the point of switching it on is to see the backlog it has been
  # hiding — which on day one is three artifacts between 5 and 41 minors behind.
  @impl true
  def shadow_until, do: nil

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "CURRENCY: bump the pin in infrastructure/roles/<role>/defaults/main.yml AND the " <>
      "matching declared_version in OpsCenter.Security.VendorArtifacts — the manifest test " <>
      "fails the build if they disagree. Read the changelog before bumping: firecracker and " <>
      "meilisearch are many minors behind, so these are upgrades to stage, not to apply " <>
      "blind. A base-image rebuild and a host roll usually follow. " <>
      "ADVISORY: check the affected range against what we actually run before acting — a " <>
      "published advisory is not automatically ours. GHSA-776c-mpj7-jm3r needs firecracker " <>
      ">= 1.13.0 and does not reach our 1.8.0. Check the execution path too: the finding " <>
      "says whether the affected binary is one we invoke."
  end

  # Findings come from VendorArtifactCheck, never from the tick below.
  @impl true
  def job_fired?, do: true

  @impl true
  def evaluate, do: []
end

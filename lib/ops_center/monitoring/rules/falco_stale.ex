defmodule OpsCenter.Monitoring.Rules.FalcoStale do
  @moduledoc """
  B-1444: **the host's Falco detection ruleset or engine is behind upstream.**

  ## Why a security tool needs this specifically

  Falco earns its keep by detecting *current* threats, so a Falco that is
  predictable and stale is worth much less than the effort of running it. Both
  of its halves had drifted in opposite directions:

    * the ENGINE floated on `state: latest`, so editing a detection rule could
      upgrade the agent fleet-wide as an undeclared side effect, and
    * the RULES had not moved since 2026-07-30, because
      `falcoctl-artifact-follow` is masked (B-836/B-873) and nothing replaced it.

  B-1441 fixed the position — pinned the engine, adopted rules 5.2.0. This rule
  is what stops the position going stale again. `MajorVersionAvailable` already
  wrote the policy down, and its moduledoc names this exact case: *"Falco sat on
  0.43.1 while 0.44.1 shipped, on a security tool, because a pin removed the
  question rather than answering it."* A pin is the mechanism that makes a bump
  visible; without a detector it is just a freeze.

  ## Detect automatically, apply deliberately

  This rule only ever *reports*. Nothing here updates anything, and
  `falcoctl-artifact-follow` stays masked — it was the wrong DELIVERY mechanism,
  not the wrong idea, because it hot-swapped detection rules on production hosts
  unattended and produced per-host drift. The symmetry with the rest of the
  programme is deliberate: `DepPackageChecker` tells you hackney is vulnerable,
  it does not bump it.

  ## Notify, and it will stay lit

  Like `MajorVersionAvailable` and `HostUpdatesPending`, this is a standing
  decision to be scheduled, not an event. Adopting a ruleset means reading a
  diff and deploying it; that is a maintenance-window action, never a 3am page.
  It is scoped per `(server, component)` so moving one host clears only that host
  and a partial rollout stays visible — the failure mode B-1440 hid for seven
  weeks when a build host alone sat on a stale base image.

  ## Ownership

  `FalcoCurrencyCheck` raises these and `FalcoCurrencyCheck` resolves them
  (`job_fired?`), so the monitoring tick never resolves them by absence — the
  B-1071 trap that `HostVulnerable` documents.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :gap, action: nil, note: "Engine bump could follow the B-1600 PR route; rule swaps stay human."}

  @impl true
  def runbook_path, do: "falco-stale.md"

  @impl true
  def route, do: :notify

  # Not shadowed. The volume is bounded by upstream's release cadence across
  # five hosts and two components, and the whole point of switching it on is to
  # see the backlog it has been hiding.
  @impl true
  def shadow_until, do: nil

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "RULES: fetch the new ruleset into the repo " <>
      "(infrastructure/roles/falco/files/falco_rules.yaml), keeping it byte-identical " <>
      "to upstream so the next refresh stays a clean diff, bump falco_rules_version, " <>
      "READ THE DIFF — upstream often absorbs a local exception, which is a chance to " <>
      "delete one of ours (B-1441) — then deploy and refresh the FIM references. " <>
      "ENGINE: bump falco_version in the role defaults deliberately; it is pinned so " <>
      "apt will not move it. Do NOT unmask falcoctl-artifact-follow to fix either: " <>
      "unattended rule swapping on production hosts is what caused B-836/B-873."
  end

  # Findings come from `FalcoCurrencyCheck`, never from the tick below. Without
  # this the monitoring loop resolves them by absence the moment they are raised.
  @impl true
  def job_fired?, do: true

  @impl true
  def evaluate, do: []
end

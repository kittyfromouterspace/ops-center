defmodule OpsCenter.Monitoring.Rules.HostSecurityWarning do
  @moduledoc """
  Notify-tier catch-all for WARNING-severity host security events that aren't
  mapped to a more specific rule in `Security.EventHandler`.

  Before this existed, `EventHandler.dispatch_event/1` defaulted *any* unmapped
  WARNING Falco rule to the page-tier `HostCriticalEvent` — so a benign stock
  rule like `Read sensitive file untrusted` paged on every systemd unit start
  (2026-06-29). The correct default for an unmapped WARNING is notify, not page:
  CRITICAL-severity events still default to `HostCriticalEvent`, and any rule
  that should escalate is mapped explicitly in `EventHandler.@rule_modules`.

  Source: Falco (any unmapped WARNING rule) or PeriodicScanner.

  ## Why this one needs a TTL and its neighbours do not (B-1062)

  `evaluate/0` returns `[]` — findings arrive out-of-band from
  `Security.EventHandler` when an event lands. So this rule can open an alert
  and has no way to close one: there is no condition for a later tick to
  re-check, and the rule is deliberately absent from `Monitoring.Registry`, so
  the dispatch sweep skips it too.

  The PeriodicScanner-backed rules next door look identical and behave the
  opposite way. `HostUnexpectedProcess` resolves within a minute (a compute host's
  coding-agent row opened 10:21:53 and closed 10:22:05) because the scanner
  re-reports the whole process set every 60 s — absence next scan IS the
  resolution. Falco events have no re-report, which is why only the
  Falco-sourced rows became immortal: four of them, from one operator's
  fleet-wide `grep /etc/sudoers` on 2026-08-10, still active a day later and
  filling half the queue.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Security tier."}

  @impl true
  def runbook_path, do: "host-security-warning.md"

  @impl true
  def route, do: :notify

  # Long enough that a real, recurring read holds the queue across a working
  # session — each recurrence bumps the alert and restarts this clock — and
  # short enough that a one-off is gone before the next shift reads the queue.
  @impl true
  def event_ttl_ms, do: to_timeout(hour: 4)

  @impl true
  def slo_id, do: "G"

  @impl true
  def remediation_hint do
    "An unmapped WARNING-severity host security event fired. Identify the Falco " <>
      "rule (in the message) and the process/file involved. If it's a recurring " <>
      "benign host internal, tune its exception in the falco role " <>
      "(infrastructure/roles/falco/templates/firecracker-host.yaml.j2). If it " <>
      "should page, map it to HostCriticalEvent in Security.EventHandler."
  end

  @impl true
  def evaluate, do: []
end

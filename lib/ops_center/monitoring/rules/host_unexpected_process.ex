defmodule OpsCenter.Monitoring.Rules.HostUnexpectedProcess do
  @moduledoc """
  Notify on a suspicious process on a host.

  Two sources with different models (check the event `source`):

    * `falco` — `unexpected_process_on_host`, since 2026-06-29 an attack-SHAPE
      detector: exec from a tmp/world-writable dir, fileless (memfd) or deleted
      binary, or a web-facing daemon spawning a shell. Genuinely worth a look.
    * `process_scan` — PeriodicScanner (H1), still the `host_allowed_binaries`
      allowlist: a running exe not on the whitelist.
  """

  use OpsCenter.Monitoring.Rule

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :human, action: nil, note: "Security tier: the allowlist is NOT the fix for an attack-shape exec."}

  @impl true
  def runbook_path, do: "host-unexpected-process.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "G"

  @impl true
  def shadow_until, do: ~U[2026-06-26 00:00:00Z]

  @impl true
  def remediation_hint do
    "If source=falco: an attack-shape exec (tmp/memfd/deleted/daemon-shell) — " <>
      "investigate the exepath + parent; the allowlist is NOT the fix. If " <>
      "source=process_scan and the binary is legitimate: add it to " <>
      "host_allowed_binaries in infrastructure/roles/falco/defaults/main.yml and " <>
      "re-run `ansible-playbook playbooks/site.yml --tags falco`."
  end

  @impl true
  def evaluate, do: []
end

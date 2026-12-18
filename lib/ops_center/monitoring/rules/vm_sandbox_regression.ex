defmodule OpsCenter.Monitoring.Rules.VmSandboxRegression do
  @moduledoc """
  Pages when the per-host sandbox guard (`fc-sandbox-guard.timer`, B-2753)
  finds a running firecracker VMM outside the posture the fleet declares.

  The guard runs every 2 minutes on every firecracker host and verifies each
  VMM process against `/etc/fusebox/env`:

    * sandbox expected for that VM  → `NoNewPrivileges` must be on, and
      `CapEff` must be ⊆ {CAP_NET_ADMIN, CAP_DAC_OVERRIDE} (root mode) or
      exactly empty (uid mode);
    * uid drop expected for that VM → the VMM must run as the `firecracker`
      user, not uid 0;
    * any mode                      → `--no-seccomp` is a violation.

  This is the persistent regression signal for B-2716/B-2753: a deploy, a hand
  edit or a config roll that silently drops the sandbox (the ticket's example:
  `FUSEBOX_VM_SANDBOX` reset to off — the env is the declared posture, so a
  deliberate posture change happens in Ansible and the expectation follows it).

  Events arrive out-of-band via `/api/internal/security/events` →
  `Security.EventHandler` (rule name `vm_sandbox_regression` → this module).

  ## Why a dedicated rule instead of the `HostCriticalEvent` default

  Same reason as `UnexpectedPublicPort` (B-2723): the default is
  registry-registered, so the dispatch sweep resolves its alerts on the next
  tick — a VMM that runs unsandboxed for hours would produce a 3-second page
  and a clean board. A sandbox regression is a STATE. This module is
  deliberately NOT registered in the Registry and declares an `event_ttl_ms`
  of 2 hours (≈ 60 guard cycles): each violation re-opens the alert while the
  bad process runs, and it ages out ~2 h after the process is gone.
  """

  use OpsCenter.Monitoring.Rule

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note: "Security tier: a VMM outside the sandbox posture is one cookie away from host root."
    }

  # ~60 guard cycles. The alert stays open while the offending VMM runs and
  # ages out quietly after the process is gone (M11: no self-announced
  # recovery page).
  @impl true
  def event_ttl_ms, do: to_timeout(hour: 2)

  @impl true
  def runbook_path, do: "vm-sandbox-regression.md"

  @impl true
  def route, do: :page

  @impl true
  def remediation_hint do
    "Find the VMM (the alert names the host, VM and pid). Check its unit " <>
      "properties (`systemctl show fusebox-vm-<vm> -p NoNewPrivileges -p CapabilityBoundingSet`) " <>
      "and the posture it should have (/etc/fusebox/env on the host). If the " <>
      "posture is right and the unit is wrong, restart the VM (fusebox recreates " <>
      "the unit from Fusebox.Systemd.Run). If the POSTURE was silently changed, " <>
      "restore it from Ansible (group_vars/firecracker_hosts.yml) — never by " <>
      "hand on the host."
  end

  @impl true
  def evaluate do
    []
  end
end

defmodule OpsCenter.Monitoring.Rules.UndeclaredVm do
  @moduledoc """
  B-826: a VM is RUNNING that nothing declares — the mirror of
  `ManagedServiceDown`, and the mechanism that finds the next chat-vm before it
  breaks rather than after.

  `ManagedServiceDown` asks "is everything we declared alive?". That only ever
  finds problems with things someone already thought to write down. This asks the
  opposite question: **is everything alive something we declared?** A VM
  belonging to nothing is either something that should be managed and currently
  is not, or something that should not be running. Both want a human; neither was
  visible.

  ## Why this needed its own ticket after B-590

  B-590 shipped the observation in 2026-07 — `running_vms` has returned chat-vm
  with `project: null, registered: false` ever since, titled, literally, "surface
  adopted-but-unregistered VMs (chat-vm was invisible to the whole control
  plane)". Four days later chat-vm was down on both hosts and nothing fired.

  The gap is not observation, it is that observation was **available to a human
  who asks**. A row in a tool output nobody runs is not monitoring. This rule is
  the difference between a fact being obtainable and a fact being noticed.

  ## What counts as declared

  A running VM is accounted for if either:

    * `registered: true` — its name matches a Project, i.e. the reconciler owns
      it; or
    * a `ManagedService` row carries its name, and that row's `hosts` includes
      this host (an empty `hosts` list means "anywhere").

  Note the row is honoured **regardless of `kind` or `enabled`**. A parked
  (`enabled: false`) declaration still means somebody wrote this thing down —
  parking it says "do not check its liveness", not "pretend it is unknown". And
  `:ignored` rows exist precisely to be the silence, so they must count here.

  ## Severity, and why it is deliberately `:info`

  This is a hygiene signal, not a page. An always-red hygiene signal trains
  people to ignore hygiene signals — the exact failure `be_build_agent` has been
  demonstrating (B-819), where a permanently-DOWN backend became furniture.

  So the steady state must be CLEAN, and it is: measured on the live fleet
  2026-07-30, 18 running VMs, of which the only two unregistered were both
  chat-vm — already declared by B-825. Residue zero. If this rule starts
  chattering, the answer is a declaration or an `:ignored` row, never a threshold.

  ## Fails silent, not loud

  If the kernel-truth scan is unavailable the rule reports nothing. "I cannot see
  the fleet" must not render as "the fleet is full of undeclared VMs" — inverting
  that would produce a fleet-wide alert storm from a single RPC timeout, which is
  worse than the gap this closes.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Declaring or stopping an unknown VM is a decision."}

  @impl true
  def runbook_path, do: "managed-service-down.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-08-14 00:00:00Z]

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "A VM is running that neither a Project nor a ManagedService declares. " <>
      "Decide which it is: something that should be managed (add a ManagedService " <>
      "row with its liveness + recovery, per B-825), or something that should not " <>
      "be running (stop it). If it is genuinely known-and-unmanaged — a one-off " <>
      "debugging VM, say — declare it `kind: :ignored` with an owner, so the " <>
      "silence is a recorded decision rather than a name in a source file."
  end

  @impl true
  def evaluate do
    case safe_read(ManagedService) do
      {:ok, services} -> findings_for(running_vms(), services)
      _ -> []
    end
  end

  @doc """
  Pure decision core (public for testing).

  `vms` is the `running_vms` shape: maps with `"server"`, `"vm_name"` and
  `"registered"`. `:unavailable` yields no findings — see the moduledoc on why
  this fails silent.
  """
  @spec findings_for([map()] | :unavailable, [struct()]) :: [Finding.t()]
  def findings_for(:unavailable, _services), do: []

  def findings_for(vms, services) when is_list(vms) do
    # A VM with no name yet is one fusebox is still creating (2026-10-09 and
    # 10-15: "Undeclared VM  is running", clear a tick later). A nameless
    # firecracker process that persists is `host_unexpected_process`'s finding.
    for vm <- vms, named?(vm), not accounted?(vm, services) do
      name = vm["vm_name"]
      server = vm["server"]

      %Finding{
        rule_module: __MODULE__,
        scope_key: "#{name}/#{server}",
        severity: :info,
        message:
          "Undeclared VM #{name} is running on #{server}: it matches no Project " <>
            "and no ManagedService. Declare it (with recovery), stop it, or mark " <>
            "it kind: :ignored.",
        metadata: %{
          "vm_name" => name,
          "server" => server,
          "image" => vm["image"],
          "ip" => vm["ip"],
          "pid" => vm["pid"],
          "heartbeating" => vm["heartbeating"],
          "remediation_hint" => remediation_hint()
        }
      }
    end
  end

  def findings_for(_vms, _services), do: []

  defp named?(%{"vm_name" => name}) when is_binary(name), do: String.trim(name) != ""
  defp named?(_), do: false

  # A Project match (registered) or ANY ManagedService row naming it on this host.
  defp accounted?(%{"registered" => true}, _services), do: true

  defp accounted?(vm, services) do
    name = vm["vm_name"]
    server = vm["server"]

    Enum.any?(services, fn s ->
      s.name == name and declared_for_host?(s, server)
    end)
  end

  # An empty `hosts` list means "anywhere" — useful for an `:ignored` row that
  # should not have to enumerate the fleet. A non-empty list is honoured exactly,
  # so a VM declared for several hosts appearing on a build host IS still drift, which is
  # a thing worth knowing.
  defp declared_for_host?(%{hosts: []}, _server), do: true
  defp declared_for_host?(%{hosts: hosts}, server) when is_list(hosts), do: server in hosts
  defp declared_for_host?(_s, _server), do: false

  defp running_vms do
    case OpsCenter.RunningVms.gather() do
      %{error: nil, vms: vms} when is_list(vms) -> vms
      _ -> :unavailable
    end
  rescue
    e ->
      Logger.warning("UndeclaredVm: kernel-truth scan failed: #{Exception.message(e)}")
      :unavailable
  end
end

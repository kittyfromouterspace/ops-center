defmodule OpsCenter.Monitoring.Rules.UndeclaredUnit do
  @moduledoc """
  B-836: a host systemd UNIT is running that nothing declares — the other half of
  B-826, which shipped default-deny for VMs.

  ## Why the unit half needed its own ticket

  `ControlPlaneUnitFailed` asks "are the units we watch alive?". It structurally
  cannot answer the mirror question, because since B-824 the watch-list comes
  **from** the declarations: every unit it can see is already declared, so the
  residue is always empty. Not because the answer is empty — because the feed
  could not express it.

  Fusebox now reports the whole running set with each unit's `FragmentPath`
  (B-836, `Fusebox.HostFacts.parse_running_units/1`).

  ## Where the policy lives, and why here rather than in fusebox

  Fusebox applies **no** filter. It observes (§1.4); ops_center decides (§1.1).

  That was the pivotal design choice. The obvious implementation is to have
  fusebox report only "interesting" units — say, those outside the distro's own
  unit paths. It gives a much smaller payload, and it is the same mistake B-824
  exists to correct: the fleet's notion of what counts would live in daemon
  source, needing a fleet-wide deploy to change, and an operator could not see
  *why* something was or was not reported without reading that source.

  So every running service is reported, and what is furniture is a **declared
  fact** — an `:ignored` `ManagedService` row with an owner and a reason. That is
  B-826's rule applied consistently: silencing a thing is a decision on the
  record, not a name in an exclusion list.

  It also measurably would not have worked. `epmd.service` runs on a build host and
  a build host and nowhere else — a real asymmetry, and exactly the "why is this
  here?" this rule exists to raise — and it lives in `/usr/lib/systemd/system`,
  so a vendor-path filter would have dropped it silently.

  ## `fragment_path` earns its place twice

  * **Triage.** `/etc/systemd/system/x.service` means we installed it;
    `/usr/lib/...` means the distro did. The finding carries it, so that question
    is answered before anyone opens a terminal.
  * **Templated units.** systemd reports the TEMPLATE path for an instance, so
    `user@0.service` and `getty@tty1.service` are matched by declarations named
    `user@.service` / `getty@.service`. One row covers every instance, without
    this rule knowing anything about systemd's naming rules.

  ## Severity, and why the steady state must be clean

  `:info`, like `UndeclaredVm`. This is a hygiene signal, and an always-amber
  hygiene signal teaches people to ignore hygiene signals — the failure
  `be_build_agent` has been demonstrating since B-819. If it starts chattering
  the answer is a declaration or an `:ignored` row, never a threshold.

  ## Fails silent, not loud

  A host that reports no `running_units` (an older fusebox, or a failed scan)
  produces nothing. "I cannot see this host" must not render as "this host runs
  nothing that is declared" — inverting that would turn one stale row into a
  fleet-wide storm, which is worse than the gap being closed.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Declaring or stopping an unknown unit is a decision."}

  @impl true
  def runbook_path, do: "managed-service-down.md"

  @impl true
  def route, do: :notify

  # The fleet has three real residues on the day this ships (falcoctl-artifact-follow
  # on several hosts, node_exporter on several hosts, epmd on several hosts). Two are
  # resolved by an Ansible run and one by a declaration; shadow until those have
  # happened, so the rule's first notify is about the fleet and not the rollout.
  @impl true
  def shadow_until, do: ~U[2026-08-14 00:00:00Z]

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "A systemd service is running that no ManagedService declares. Decide which " <>
      "it is: something that should be managed (add a row with its liveness + " <>
      "recovery), something that should not be running (stop it — and fix the " <>
      "Ansible role that left it running), or known-and-unmanaged base-OS " <>
      "furniture (declare it `kind: :ignored` with an owner and a reason). The " <>
      "finding carries the unit's FragmentPath: `/etc/systemd/system/...` means " <>
      "we installed it, `/usr/lib/...` means the distro did."
  end

  @impl true
  def evaluate do
    with {:ok, facts} <- safe_read(HostFact),
         {:ok, services} <- safe_read(ManagedService) do
      Enum.flat_map(facts, &findings_for(&1.server_name, &1.running_units, services))
    else
      _ -> []
    end
  end

  @doc """
  Pure decision core (public for testing).

  `units` is the reported inventory for `host`: maps with `"unit"` and
  `"fragment_path"`. An empty/absent inventory yields no findings — see the
  moduledoc on why this fails silent.
  """
  @spec findings_for(String.t(), [map()] | nil, [struct()]) :: [Finding.t()]
  def findings_for(_host, nil, _services), do: []
  def findings_for(_host, [], _services), do: []

  def findings_for(host, units, services) when is_list(units) do
    for %{"unit" => unit} = u <- units, not declared?(unit, u["fragment_path"], host, services) do
      %Finding{
        rule_module: __MODULE__,
        scope_key: "#{unit}/#{host}",
        severity: :info,
        message:
          "Undeclared unit #{unit} is running on #{host} " <>
            "(#{origin(u["fragment_path"])}): no ManagedService declares it. " <>
            "Declare it, stop it, or mark it kind: :ignored.",
        metadata: %{
          "unit" => unit,
          "server" => host,
          "fragment_path" => u["fragment_path"],
          "remediation_hint" => remediation_hint()
        }
      }
    end
  end

  def findings_for(_host, _units, _services), do: []

  # A row naming the unit — or, for a templated instance, naming its TEMPLATE.
  #
  # Honoured regardless of `kind` or `enabled`, exactly as `UndeclaredVm` does: a
  # parked declaration still means somebody wrote this thing down. Parking says
  # "do not check its liveness", not "pretend it is unknown", and `:ignored` rows
  # exist precisely to be the silence.
  defp declared?(unit, fragment_path, host, services) do
    names = [unit | template_name(fragment_path)]

    Enum.any?(services, fn s -> s.name in names and declared_for_host?(s, host) end)
  end

  # systemd reports the template's path for an instance unit, so the basename of
  # `/usr/lib/systemd/system/user@.service` is the name one row can declare to
  # cover `user@0`, `user@1000`, and any future instance. Guarded on the `@` so a
  # plain unit whose file was renamed cannot be matched by an unrelated name.
  defp template_name(path) when is_binary(path) do
    base = Path.basename(path)

    if base != "" and String.contains?(base, "@"), do: [base], else: []
  end

  defp template_name(_), do: []

  # An empty `hosts` list means "anywhere" — what the base-OS furniture rows use,
  # so they need not enumerate the fleet. A non-empty list is honoured exactly, so
  # a unit declared for several hosts that appears on a build host IS still drift.
  defp declared_for_host?(%{hosts: []}, _host), do: true
  defp declared_for_host?(%{hosts: hosts}, host) when is_list(hosts), do: host in hosts
  defp declared_for_host?(_s, _host), do: false

  defp origin(nil), do: "no unit file — transient or generated"

  defp origin(path) do
    if String.starts_with?(path, "/usr/lib/systemd/system/") or
         String.starts_with?(path, "/lib/systemd/system/"),
       do: "distro package: #{path}",
       else: "locally installed: #{path}"
  end
end

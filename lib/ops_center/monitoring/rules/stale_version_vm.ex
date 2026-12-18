defmodule OpsCenter.Monitoring.Rules.StaleVersionVm do
  @moduledoc """
  B-1060: a VM is running at a version nobody wants — the leak `OrphanVmReaper`
  is shaped so it cannot see.

  ## The gap

  On 2026-08-11 a compute host was running `example-app-28e541028927` (12 h) and
  `other-app-1b9962ee92b7` (40 h) after both projects had converged onto
  newer hashes. `deployment_status` reported every replica converged, nothing
  alerted, and the host went to 8.1 GB available of 64 GB with zram at 100%
  before OOM-killing a example_app ingest VM.

  `OrphanVmReaper` is built for exactly this and could not see it, because it
  reads `replica_states`: an orphan there is a row whose `observed_version`
  differs from `desired_version`. But a ReplicaState row is keyed
  `(project, server, placement)` — so the OLD and NEW VM of one placement write
  to the SAME row, last-writer-wins, and the new VM's heartbeat overwrites the
  old one's within a tick. **The row reads converged while two VMs run.**

  That is a §1.4 problem rather than a query bug: the VM set was being inferred
  from a derived, keyed table instead of observed from the host. So this rule
  observes the host. `OpsCenter.RunningVms.gather/0` (B-590) fans
  `Fusebox.KernelTruth.scan/0` across every connected node and returns one row
  per actual `firecracker --id` process.

  ## Why `UndeclaredVm` doesn't already cover it

  `UndeclaredVm` (B-826) consumes the same inventory and asks "does this VM
  belong to any project?". A stale-hash VM does belong to one — it is
  `registered: true` — so it is accounted for and that rule stays silent, by
  design. Between the two rules nobody was asking the other question: **is this
  VM's hash the one we want?** This is that question.

  ## What is excused, and why the grace is generous

  A swap legitimately runs two VMs of one placement at once, and with
  `rollout_strategy: :drain_when_idle` the outgoing VM is held up to
  `max_drain_seconds` (3600) waiting to go idle. So a hash is excused when it is
  the `target_version` or `previous_version` of a SwapAttempt for that project
  that is open, or ended within `@swap_grace_ms` — comfortably past the drain
  budget, so a normal slow deploy never reaches this rule. `SwapDrainStalled`
  owns the in-swap hold; this rule owns what is left when the swap is over.

  Excusing per PROJECT rather than per (server, placement) is deliberate slack:
  it can only ever suppress, never invent, and a co-located placement mid-swap
  should not make its neighbour look like a leak.

  ## A leak is superseded IN PLACE (B-1883)

  A stale hash alone is not a leak. During a rolling deploy the later-ordered
  server deliberately keeps its ONE VM on the old version until the earlier
  server converges — and a failed swap leaves the old VM serving. On 2026-10-10
  this rule called both other_app servers' only VMs "leaked" with a hint
  to `fusebox-ctl stop` them; an agent recycled a compute host's, and the rolling and
  HAProxy-swing gates deadlocked with production on one VM.

  So a finding requires a sibling: the SAME host must also run a non-stale VM of
  the same placement (same name with the hash suffix stripped). That is exactly
  the B-1060 shape — old and new VM of one placement on one host, the row
  reading converged. A host's only VM of a placement at an old hash is "not yet
  deployed", which the convergence rules own, and stopping it is never the fix.

  ## Fails silent

  If the kernel-truth scan is unavailable the rule reports nothing, for
  `UndeclaredVm`'s reason: "I cannot see the fleet" must never render as "the
  fleet is full of orphans", or one RPC timeout becomes a fleet-wide alert storm.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :converger,
      action: nil,
      note:
        "OrphanVmReaper / swap reap stop leaked VMs. NOT recycle_vm (per-server, cannot target one of two co-located placements)."
    }

  # Past the 3600 s `max_drain_seconds` force-reap, so a legitimately-held
  # outgoing VM is never reported while the swap that owns it is still running
  # out its budget.
  @swap_grace_ms to_timeout(minute: 90)

  # `<dashed-slug>[-<placement>]-<hash12>`. Anything without this suffix is not
  # version-addressed (chat-vm, pool-*) and is not this rule's business.
  @hash_suffix ~r/-([0-9a-f]{12})$/

  @impl true
  def runbook_path, do: "stale-version-vm.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: nil

  # Shadow first (B-247 detect-before-act): the fleet has never had this
  # question asked of it, so the first 30 days are for finding out what a
  # legitimate long-lived off-version VM looks like before it reaches a channel.
  #
  # Pushed 2026-09-10 -> 2026-10-18 (B-1060). The first window expired
  # unattended and the rule graduated itself into `:notify` on the calendar
  # rather than on the evidence — `Monitoring.in_shadow?/1` only compares this
  # date to `utc_now()`, so nobody has to look. In the 10 days that followed it
  # sent 17 notifications: 16 lasted a single tick, none carried the real-leak
  # signature, and they name the OUTGOING generation of a deploy across several
  # hosts within the same two seconds. That is the window `@swap_grace_ms` is
  # supposed to excuse and does not. Re-shadowed until the grace is fixed; the
  # detection is sound (it named both leaked VMs on 2026-08-11 while
  # deployment_status called every replica converged), the calibration is not.
  @impl true
  def shadow_until, do: ~U[2026-10-18 00:00:00Z]

  @impl true
  def remediation_hint do
    "A VM is running at a hash that is neither the project's desired_version nor " <>
      "part of a recent swap — a leaked VM holding memory nothing accounts for. " <>
      "Confirm with `fusebox-ctl list` on that host (the control plane will say " <>
      "converged; it is describing the OTHER VM of the same placement). Before " <>
      "stopping anything, confirm that current VM of the same placement IS running " <>
      "beside it and is UP in HAProxy — if the stale VM is the host's only VM of the " <>
      "placement it is SERVING (rolling hold / failed swap), and stopping it can " <>
      "deadlock the rollout (B-1883). Stop it " <>
      "by name: `fusebox-ctl stop <vm_name>` — NOT recycle_vm, which is per-server " <>
      "and cannot target one of two co-located placements. If several VMs are " <>
      "listed at once, suspect the reap rather than the VMs: a fusebox whose " <>
      "registry has lost its VMs reports reaps it never performed (B-1057). " <>
      "Runbook: stale-version-vm.md."
  end

  @impl true
  def evaluate do
    with {:ok, projects} <- safe_read(Project),
         {:ok, intents} <- safe_read(ProjectIntent),
         {:ok, swaps} <- safe_read(SwapAttempt) do
      slug_by_id = Map.new(projects, &{&1.id, &1.slug})

      desired =
        for intent <- intents,
            slug = Map.get(slug_by_id, intent.project_id),
            into: %{},
            do: {slug, intent.desired_version}

      findings_for(running_vms(), desired, excused_by_slug(swaps, slug_by_id, DateTime.utc_now()))
    else
      _ -> []
    end
  end

  @doc """
  Pure decision core (public for testing).

  `vms` is the `running_vms` shape: maps with `"server"`, `"vm_name"`,
  `"project"` and `"registered"`. `desired_by_slug` and `excused_by_slug` are
  both keyed by project slug — the key the inventory already resolved, so no
  relationship has to be loaded on a 1-minute tick. `:unavailable` yields no
  findings.
  """
  @spec findings_for([map()] | :unavailable, %{String.t() => String.t() | nil}, %{
          String.t() => MapSet.t()
        }) :: [Finding.t()]
  def findings_for(:unavailable, _desired, _excused), do: []

  def findings_for(vms, desired_by_slug, excused_by_slug) when is_list(vms) do
    classified =
      for vm <- vms,
          {:ok, slug, hash12} <- [version_addressed(vm)],
          Map.has_key?(desired_by_slug, slug) do
        {vm, slug, hash12, stale?(hash12, Map.get(desired_by_slug, slug), Map.get(excused_by_slug, slug))}
      end

    # (server, placement base) pairs that have a current VM running beside them.
    superseded =
      for {vm, _slug, _hash12, false} <- classified, into: MapSet.new(), do: placement_key(vm)

    for {vm, slug, hash12, true} <- classified, MapSet.member?(superseded, placement_key(vm)) do
      finding(vm, slug, hash12, Map.get(desired_by_slug, slug))
    end
  end

  def findings_for(_vms, _desired, _excused), do: []

  defp finding(vm, slug, hash12, desired_version) do
    name = vm["vm_name"]
    server = vm["server"]
    desired12 = short(desired_version)

    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{name}/#{server}",
      severity: :warning,
      message:
        "VM #{name} on #{server} is running #{slug} at #{hash12}, which is neither the " <>
          "desired version (#{desired12}) nor part of a recent swap — a leaked VM holding " <>
          "resources nothing accounts for. The replica row reads converged because the " <>
          "CURRENT VM of the same placement overwrites it.",
      metadata: %{
        "vm_name" => name,
        "server" => server,
        "project" => slug,
        "observed_hash" => hash12,
        "desired_version" => desired_version,
        "heartbeating" => vm["heartbeating"],
        "pid" => vm["pid"],
        "remediation_hint" => remediation_hint()
      }
    }
  end

  # A hash is stale when it is neither what we want nor part of a live-ish swap.
  # An intent with NO desired_version yet (a project that has never built) is not
  # evidence that a running VM is wrong, so it is left alone.
  defp stale?(_hash12, nil, _excused), do: false

  defp stale?(hash12, desired_version, excused) do
    not prefix?(hash12, desired_version) and
      not MapSet.member?(excused || MapSet.new(), hash12)
  end

  @doc """
  Per project slug: every hash a swap is entitled to have running right now,
  from attempts that are open or ended within `@swap_grace_ms`. Public for
  testing the grace boundary directly.
  """
  @spec excused_by_slug([struct()], %{term() => String.t()}, DateTime.t()) :: %{
          String.t() => MapSet.t()
        }
  def excused_by_slug(swaps, slug_by_project_id, now) do
    swaps
    |> Enum.filter(&recent_or_open?(&1, now))
    |> Enum.reduce(%{}, fn swap, acc ->
      case Map.get(slug_by_project_id, swap.project_id) do
        nil ->
          acc

        slug ->
          hashes =
            [swap.target_version, swap.previous_version]
            |> Enum.reject(&is_nil/1)
            |> MapSet.new(&short/1)

          Map.update(acc, slug, hashes, &MapSet.union(&1, hashes))
      end
    end)
  end

  defp recent_or_open?(%{ended_at: nil}, _now), do: true

  defp recent_or_open?(%{ended_at: %DateTime{} = ended}, now),
    do: DateTime.diff(now, ended, :millisecond) < @swap_grace_ms

  defp recent_or_open?(_swap, _now), do: false

  # Only VMs the inventory matched to a project are in scope; an unregistered VM
  # is `UndeclaredVm`'s business, and double-reporting it would just make both
  # rules noisier.
  defp version_addressed(%{"registered" => true, "vm_name" => name, "project" => slug})
       when is_binary(name) and is_binary(slug) do
    case Regex.run(@hash_suffix, name) do
      [_, hash12] -> {:ok, slug, hash12}
      _ -> :skip
    end
  end

  defp version_addressed(_vm), do: :skip

  defp placement_key(%{"server" => server, "vm_name" => name}), do: {server, Regex.replace(@hash_suffix, name, "")}

  defp prefix?(hash12, full) when is_binary(full), do: String.starts_with?(full, hash12)
  defp prefix?(_hash12, _full), do: false

  defp short(nil), do: nil
  defp short(hash) when is_binary(hash), do: String.slice(hash, 0, 12)

  defp running_vms do
    case OpsCenter.RunningVms.gather() do
      %{error: nil, vms: vms} when is_list(vms) -> vms
      _ -> :unavailable
    end
  rescue
    e ->
      Logger.warning("StaleVersionVm: kernel-truth scan failed: #{Exception.message(e)}")
      :unavailable
  end
end

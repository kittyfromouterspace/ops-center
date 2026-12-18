defmodule OpsCenter.Monitoring.Rules.SwapDrainStalled do
  @moduledoc """
  B-877: **a swap is holding the outgoing VM waiting for a drain that isn't coming.**

  ## What it catches

  Under `rollout_strategy: :drain_when_idle`, `Reconciler.evaluate/1` parks a swap
  in `:swap_wait_idle` until the OUTGOING guest self-reports `drain_safe`, bounded
  by `max_drain_seconds` (1 h default). That is a **pure hold**: the old VM keeps
  running, keeps its memory, and keeps every device it was given — including a
  sidecar zvol.

  For a placement that goes idle this is a few seconds. For one that never does,
  it is the full hour, every deploy.

  ## Why it needs an alert rather than a comment in the code

  Nothing surfaces it. `deployment_status` reports `converged: true` the moment
  the NEW VM heartbeats at the desired version — truthful about the *version* and
  entirely silent about the second VM still running underneath. On 2026-08-02
  three example_app placements held old VMs and it was found only by running
  `fusebox-ctl list` by hand, while chasing something else.

  What that cost: the co-mount window B-872 describes is not the four swap phases
  it looks like — it is however long this hold lasts. `compute` (never-idle
  DuckDB) held longest AND was the only placement writing to its scratch, and
  took 1421 ext4 errors. `parse` reported `drain_safe` immediately, reaped, and
  took none. The damage tracked the hold exactly.

  B-872's fix stops sidecar placements from entering the drain window with two
  VMs at all, so the corruption path is closed. This rule covers what remains:
  the RAM (16-32 GB per held VM on hosts that have OOM'd from doubled VMs
  before, 2026-06-22), and the fact that a never-idle placement silently degrades
  `drain_when_idle` into "hold an hour, then force-reap and interrupt the job
  anyway" — the worst of both.

  ## Fires when

  An OPEN `SwapAttempt` has sat in `:swap_drain` past `@warn_after_seconds`.
  `:swap_wait_idle` is a decision, not a stored phase — the comment in
  `reconciler.ex` is explicit that the phase column stays `:swap_drain` through
  the hold — so the stored phase plus `last_phase_at` is the honest signal.

  Warning tier and notify route: a long drain is legitimate, so this is "look at
  this", not "wake up". Critical once it is close to `max_drain_seconds`, because
  past that the reconciler force-reaps and interrupts whatever the guest was
  protecting.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :converger,
      action: nil,
      note: "The swap force-reaps at max_drain_seconds. NOT recycle_vm (cannot target the old placement)."
    }

  # A normal drain settles in well under a minute; `@swap_drain_seconds` in the
  # reconciler is 15. Ten minutes is comfortably past "just slow" without being
  # so late that the force-reap has already happened.
  @warn_after_seconds 600

  # Escalate near the force-reap. Not the exact boundary — an alert that fires as
  # the interruption happens is a post-mortem, not a warning.
  @critical_fraction_of_max_drain 0.75

  @default_max_drain_seconds 3_600

  @impl true
  def runbook_path, do: "swap-drain-stalled.md"

  @impl true
  def route, do: :notify

  @impl true
  def remediation_hint do
    "A swap is holding the OUTGOING VM waiting for it to report drain_safe. Check " <>
      "`fusebox-ctl list` on the host — you will see two VMs for this placement. " <>
      "If the guest is legitimately busy, let it finish. If it never goes idle by " <>
      "design (a continuous indexer/compute placement), `drain_when_idle` is the " <>
      "wrong strategy for it: it will hold the full max_drain_seconds every deploy " <>
      "and then force-reap mid-job anyway. To end the hold now, stop the OLD VM by " <>
      "name (`fusebox-ctl stop <slug>-<old-hash>`) — NOT recycle_vm, which is " <>
      "per-server and cannot target one of two co-located placements. " <>
      "Runbook: swap-drain-stalled.md."
  end

  @impl true
  def evaluate do
    case safe_read(SwapAttempt) do
      {:ok, attempts} -> Enum.flat_map(attempts, &finding_for/1)
      _ -> []
    end
  end

  @doc """
  Pure per-attempt decision core. `evaluate/0` is the DB-reading shell. Public for
  testing.
  """
  @spec finding_for(map()) :: [Finding.t()]
  def finding_for(attempt) do
    with true <- open?(attempt),
         true <- draining?(attempt),
         held when is_integer(held) <- held_seconds(attempt),
         true <- held >= @warn_after_seconds do
      [finding(attempt, held)]
    else
      _ -> []
    end
  end

  defp open?(%{ended_at: nil}), do: true
  defp open?(_), do: false

  # `:swap_wait_idle` is a DECISION, never a stored phase — the reconciler holds
  # the phase column at `:swap_drain` for the whole wait. Matching on the
  # decision name here would find nothing.
  defp draining?(%{phase: phase}), do: phase in [:swap_drain, "swap_drain"]
  defp draining?(_), do: false

  defp held_seconds(%{last_phase_at: %DateTime{} = at}), do: DateTime.diff(DateTime.utc_now(), at, :second)

  defp held_seconds(_), do: nil

  defp finding(attempt, held) do
    max_drain = max_drain_seconds()
    minutes = Float.round(held / 60, 1)

    severity =
      if held >= max_drain * @critical_fraction_of_max_drain, do: :critical, else: :warning

    %Finding{
      rule_module: __MODULE__,
      scope_key: scope_key(attempt),
      severity: severity,
      message:
        "swap on #{scope_key(attempt)} has held the outgoing VM for #{minutes} min waiting for " <>
          "drain_safe — both VMs are running (force-reap at #{div(max_drain, 60)} min, which " <>
          "interrupts whatever the guest is protecting)",
      metadata: %{
        "placement" => Map.get(attempt, :placement_name),
        "target_version" => Map.get(attempt, :target_version),
        "previous_version" => Map.get(attempt, :previous_version),
        "held_seconds" => held,
        "max_drain_seconds" => max_drain,
        "remediation_hint" => remediation_hint()
      }
    }
  end

  defp scope_key(attempt) do
    placement = Map.get(attempt, :placement_name) || "default"
    "#{Map.get(attempt, :project_id)}/#{Map.get(attempt, :server_id)}/#{placement}"
  end

  # Mirrors the reconciler's own resolution so the alert's numbers match the
  # behaviour it is describing.
  defp max_drain_seconds do
    Application.get_env(:ops_center, :max_drain_seconds, @default_max_drain_seconds)
  end
end

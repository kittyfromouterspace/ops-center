defmodule OpsCenter.Monitoring.Rules.ConvergenceStuck do
  @moduledoc """
  Alert 2 from the proposal: **Convergence stuck >10 min.**

  A new deploy never goes live — the phased swap is stuck in a non-:idle
  phase for longer than the worst-case swap should take. This replaces
  the legacy "stuck Deployment" alert.

  ## Why this is page-worthy

  Users see the old version indefinitely; new code/fixes never reach
  production. Unlike single-replica drift (which DNS RR absorbs), a
  stuck swap means *no* replica is converging.

  ## Detection

  For every open `SwapAttempt` (`ended_at IS NULL`): if `last_phase_at`
  is older than the *budget the reconciler itself allows that phase*,
  fire one finding scoped to the project slug.

  ## The budget is the reconciler's, not ours (B-778)

  **A monitoring rule must never fire on a state its own control loop
  considers normal and budgeted.** The threshold is not a monitoring
  policy decision — it is a restatement of a decision
  `OpsCenter.ControlPlane.Reconciler` already made. Restating it as a
  local constant guarantees the two drift apart, and they did:

  > 2026-07-28 16:45 — `ConvergenceStuck for example_app: a compute host:swap_drain`
  > paged critical while `deployment_status` showed a compute host **converged on
  > that exact target**. example_app is `:drain_when_idle`, so the swap was in
  > the reconciler's normal drain hold; the reconciler was at that moment
  > logging `phase=swap_wait_idle awaiting drain_safe (force-reap in Ns)`
  > against a 3600 s budget while this rule paged at 600 s. A 6× disagreement
  > about the meaning of "stuck", on a designed-for state, at page severity.
  > `swap_wait_idle` fired 3,571× in the preceding 14 days (p90 dwell 447 s),
  > so every drain crossing 10 min was a false page — devaluing the one rule
  > that catches genuine wedges (B-776's `zfs_create_failed`, B-706's
  > `swap_start_new` timeout).

  So the threshold is derived per phase from the reconciler's own knobs:

    * `:swap_drain` on a `:drain_when_idle` project → `max_drain_seconds()`
      plus a force-reap grace. Past that the reconciler has **already**
      force-reaped, so still sitting here IS genuinely stuck and the page
      is correct.
    * `:swap_health_check_new` → `health_check_grace_seconds/1` plus a
      rollback grace. Today's per-project overrides top out at 300 s so this
      is a no-op guard; it exists so a future budget raise cannot silently
      reintroduce the contradiction.
    * every other phase → the flat floor.

  Two properties keep this conservative:

    * the derived budget is `max/2`-clamped to the flat floor, so this can
      only ever make the rule *less* trigger-happy, never more; and
    * an attempt carrying a non-nil `error` gets the flat floor regardless
      of phase. A hold is only "normal" while nothing is failing, and
      `SwapAttempt.error` is cleared on every successful `:advance_phase`,
      so a non-nil error means the *current* phase is failing right now.

  The `defer_when` multiplier composes on top, unchanged.

  ## Coordination with manifest

  Per manifest §5.1 #8: once this rule goes authoritative, the legacy
  `Deployment` resource becomes read-only. The legacy `AlertChecker`
  (which included `check_stuck_deployments/0`) has been removed.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :converger, action: nil, note: "Convergers.SwapLedger abandons orphaned swap attempts."}

  # Deliberately longer than worst-case phased swap (~30-60s). Also the
  # FLOOR for every derived budget below — a phase-aware budget may only
  # extend this, never shorten it.
  @stuck_threshold_seconds 600

  # B-778: headroom past `max_drain_seconds` before a drain hold counts as
  # stuck. The reconciler force-reaps at the deadline, and that reap needs
  # one periodic tick (30 s) plus the `stop_vm_for_version` RPC timeout
  # (30 s, manifest §3.4) to land. 120 s is that with slack.
  @force_reap_grace_seconds 120

  # B-778: headroom past `health_check_grace_seconds` before a health-check
  # hold counts as stuck. Past the grace the reconciler rolls back, which
  # ENDS the attempt and takes it out of this rule's scope entirely; this
  # only covers the ticks it takes to get there.
  @rollback_grace_seconds 120

  @impl true
  def runbook_path, do: "convergence-stuck.md"

  @impl true
  def slo_id, do: "C"

  @impl true
  def remediation_hint do
    "Read the phase in the message first — the two cases have different fixes. " <>
      "For swap_start_new / swap_health_check_new: usually a stale target from a prior swap; " <>
      "check SwapAttempt.target_version vs intent.desired_version on /drift and abandon the " <>
      "residual attempt via the operator escape hatch. " <>
      "For swap_drain on a drain_when_idle project (example_app, build_agent): the budget shown " <>
      "in the message is max_drain_seconds, so this fired only because the reconciler's own " <>
      "force-reap did NOT land — look at the Loop and the SwapLedger converger, not at the drain."
  end

  @impl true
  def defer_when do
    [
      {:project_deploy, threshold_multiplier: 2.0}
    ]
  end

  @impl true
  def evaluate do
    # B-012: switched from ReplicaState.swap_phase != :idle to
    # SwapAttempt rows where ended_at IS NULL. Semantically equivalent;
    # cleaner query (one source of truth for "is a swap in flight").
    # The metadata payload preserves the field names other consumers
    # (Discord embed, AlertNotification history) already expect.
    with {:ok, open_attempts} <-
           safe_read(Ash.Query.filter(SwapAttempt, is_nil(ended_at))),
         {:ok, projects} <- safe_read(Project),
         {:ok, intents} <- safe_read(ProjectIntent),
         {:ok, servers} <- safe_read(Server) do
      project_by_id = Map.new(projects, &{&1.id, &1})
      intent_by_project = Map.new(intents, &{&1.project_id, &1})
      server_by_id = Map.new(servers, &{&1.id, &1})

      findings_from(open_attempts, project_by_id, intent_by_project, server_by_id)
    else
      _ -> []
    end
  end

  @doc """
  Pure core: which open attempts are stuck, as findings.

  Split out of `evaluate/0` so the phase-aware budget (B-778) is testable
  without a database. Options:

    * `:now` — the clock, defaults to `DateTime.utc_now/0`.
    * `:multiplier` — either a number applied to every project, or a
      `(slug -> number)` function. Defaults to the live `defer_when`
      lookup.
  """
  @spec findings_from(list(), map(), map(), map(), keyword()) :: [Finding.t()]
  def findings_from(open_attempts, project_by_id, intent_by_project, server_by_id, opts \\ []) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    multiplier_fun = multiplier_fun(Keyword.get(opts, :multiplier))

    open_attempts
    |> Enum.reject(fn attempt ->
      intent = Map.get(intent_by_project, attempt.project_id)
      intent && intent.paused
    end)
    |> Enum.map(fn attempt ->
      project = Map.get(project_by_id, attempt.project_id)
      intent = Map.get(intent_by_project, attempt.project_id)

      budget =
        trunc(
          phase_budget_seconds(attempt, project, intent) *
            multiplier_fun.(project && project.slug)
        )

      {attempt, budget, elapsed_seconds(attempt, now)}
    end)
    |> Enum.filter(fn {_attempt, budget, elapsed} -> is_nil(elapsed) or elapsed > budget end)
    |> Enum.group_by(fn {attempt, _budget, _elapsed} -> attempt.project_id end)
    |> Enum.flat_map(fn {project_id, stuck} ->
      build_finding(project_id, stuck, project_by_id, server_by_id)
    end)
  end

  defp multiplier_fun(nil), do: &OpsCenter.Monitoring.defer_multiplier(__MODULE__, &1)
  defp multiplier_fun(fun) when is_function(fun, 1), do: fun
  defp multiplier_fun(n) when is_number(n), do: fn _slug -> n end

  # nil `last_phase_at` is "we cannot tell how long this has been sitting" —
  # treated as stuck, as it always has been.
  defp elapsed_seconds(%{last_phase_at: %DateTime{} = ts}, now), do: DateTime.diff(now, ts, :second)

  defp elapsed_seconds(_attempt, _now), do: nil

  @doc """
  B-778: how long this phase is allowed to sit before it counts as stuck,
  read from the reconciler's own budget for that phase rather than from a
  local constant. Never returns less than `#{@stuck_threshold_seconds}` s.

  See the moduledoc for why this must not be a monitoring-local policy.
  """
  @spec phase_budget_seconds(map(), map() | nil, map() | nil) :: pos_integer()
  def phase_budget_seconds(attempt, project, intent)

  # A phase that is actively FAILING is not a budgeted hold, whatever the
  # phase. `SwapAttempt.error` is cleared on every successful
  # `:advance_phase`, so a non-nil error means the current phase is failing
  # right now — page on the flat floor.
  def phase_budget_seconds(%{error: error}, _project, _intent) when not is_nil(error), do: @stuck_threshold_seconds

  # The drain hold. Only `:drain_when_idle` projects hold here beyond the
  # fixed 15 s cool-down; for everyone else the flat floor is already ~40×
  # the expected dwell.
  def phase_budget_seconds(%{phase: :swap_drain}, project, _intent) do
    if drain_when_idle?(project) do
      max(@stuck_threshold_seconds, Reconciler.max_drain_seconds() + @force_reap_grace_seconds)
    else
      @stuck_threshold_seconds
    end
  end

  def phase_budget_seconds(%{phase: :swap_health_check_new}, _project, intent) do
    grace = Reconciler.health_check_grace_seconds(%{intent: intent})
    max(@stuck_threshold_seconds, grace + @rollback_grace_seconds)
  end

  def phase_budget_seconds(_attempt, _project, _intent), do: @stuck_threshold_seconds

  defp drain_when_idle?(%{rollout_strategy: :drain_when_idle}), do: true
  defp drain_when_idle?(_project), do: false

  defp build_finding(project_id, stuck_attempts, project_by_id, server_by_id) do
    case Map.get(project_by_id, project_id) do
      nil ->
        []

      project ->
        summary =
          Enum.map_join(stuck_attempts, ", ", fn {attempt, budget, elapsed} ->
            server = Map.get(server_by_id, attempt.server_id)
            server_name = (server && server.name) || "unknown"

            "#{server_name}:#{attempt.phase} (#{format_elapsed(elapsed)}/#{format_budget(budget)} budget)"
          end)

        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: project.slug,
            severity: :critical,
            message: "Convergence stuck for #{project.slug}: #{summary}",
            metadata: %{
              "project_slug" => project.slug,
              "stuck_replicas" =>
                Enum.map(stuck_attempts, fn {attempt, budget, elapsed} ->
                  server = Map.get(server_by_id, attempt.server_id)

                  # Keys preserved from the pre-B-012 schema so historical
                  # AlertNotification rows render consistently across the
                  # cutover. swap_phase ← attempt.phase;
                  # swap_target_version ← attempt.target_version;
                  # last_swap_error ← attempt.error;
                  # last_swap_phase_at ← attempt.last_phase_at.
                  #
                  # B-778 adds budget_seconds/elapsed_seconds so the page is
                  # self-explaining: an operator can see WHICH budget was
                  # applied without reading the rule source.
                  %{
                    server: server && server.name,
                    swap_phase: attempt.phase,
                    swap_target_version: attempt.target_version,
                    last_swap_error: attempt.error,
                    last_swap_phase_at: attempt.last_phase_at && DateTime.to_iso8601(attempt.last_phase_at),
                    budget_seconds: budget,
                    elapsed_seconds: elapsed
                  }
                end)
            }
          }
        ]
    end
  end

  defp format_elapsed(nil), do: "unknown elapsed"
  defp format_elapsed(seconds), do: format_budget(seconds)

  defp format_budget(seconds) when seconds < 120, do: "#{seconds}s"
  defp format_budget(seconds), do: "#{div(seconds, 60)}m"
end

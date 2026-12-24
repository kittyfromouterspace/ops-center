defmodule OpsCenter.Monitoring.Rules.CronOverrun do
  @moduledoc """
  B-21: a project cron runs longer than it should. Two shapes:

    * a run still marked `running` more than two minutes past its timeout:
      the runner gave up or died without recording a result;
    * the newest scheduled slot was `skipped_overlap`: the previous run was
      still in flight when the next slot came (overlap: skip).

  A cron with `alert_on_skip: false` raises only the first shape. A run that
  hits its timeout and is recorded as `timeout` is CronFailed's.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Crons.Health
  alias OpsCenter.Monitoring.Finding

  @grace_s 120

  @impl true
  def runbook_path, do: "cron-overrun.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2027-01-07 00:00:00Z]

  @impl true
  def remediation,
    do: %{owner: :human, action: nil, note: "Raise timeout_s, spread the schedule, or make the job faster."}

  @impl true
  def remediation_hint do
    "A cron outruns its slot. Compare duration_ms in cron_runs with timeout_s and the interval; " <>
      "raise timeout_s or space the schedule with set_cron, or make the job cheaper."
  end

  @impl true
  def evaluate, do: findings(Health.snapshot(), DateTime.utc_now())

  def findings(entries, now) do
    for %{cron: %{paused: false} = c} = e <- entries,
        Health.run_by_control_plane?(c),
        reason = reason(e, now),
        reason != nil do
      %Finding{
        rule_module: __MODULE__,
        scope_key: Health.scope(e),
        project: e.project,
        severity: :warning,
        message: "Cron #{c.name} on #{e.project}: #{reason}",
        metadata: %{"project" => e.project, "cron" => c.name, "timeout_s" => c.timeout_s}
      }
    end
  end

  defp reason(%{cron: c, runs: runs}, now) do
    stuck =
      Enum.find(runs, fn r ->
        (r.status == :running and r.started_at) &&
          DateTime.diff(now, r.started_at) > c.timeout_s + @grace_s
      end)

    newest_scheduled = Enum.find(runs, &(&1.trigger in [:schedule, :catch_up]))

    cond do
      stuck ->
        "the run for #{DateTime.to_iso8601(stuck.slot_at)} is still running " <>
          "#{DateTime.diff(now, stuck.started_at)}s after it started (timeout #{c.timeout_s}s)."

      c.alert_on_skip and match?(%{status: :skipped_overlap}, newest_scheduled) ->
        "the slot at #{DateTime.to_iso8601(newest_scheduled.slot_at)} was skipped for overlap: " <>
          "the previous run was still in flight."

      true ->
        nil
    end
  end
end

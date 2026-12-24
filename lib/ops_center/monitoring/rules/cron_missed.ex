defmodule OpsCenter.Monitoring.Rules.CronMissed do
  @moduledoc """
  B-21: a due cron slot never started. Two shapes:

    * the scheduler is behind: a slot more than five minutes old has not
      been acted on (the leader's CronTick is not running, or is failing
      on this cron);
    * the newest slot was recorded `skipped_missed` (the scheduler was down
      past it and `catch_up` is none or the window passed), and nothing has
      run since.

  A cron with `alert_on_skip: false` raises only the first shape. Paused
  crons never alert. Resolves once a run happens or the cursor
  catches up.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Crons.Health
  alias OpsCenter.Monitoring.Finding

  @impl true
  def runbook_path, do: "cron-missed.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2027-01-07 00:00:00Z]

  @impl true
  def remediation,
    do: %{owner: :human, action: nil, note: "Scheduler health (Oban leader, CronTick errors) is a platform fix."}

  @impl true
  def remediation_hint do
    "Cron slots are not being run. If several crons fire at once, the scheduler is down: check " <>
      "the Oban leader and CronTick errors in the logs. For one cron, read its cron_runs; a " <>
      "skipped_missed slot can be replayed with run_cron_now."
  end

  @impl true
  def evaluate, do: findings(Health.snapshot())

  def findings(entries) do
    for %{cron: %{paused: false} = c} = e <- entries,
        Health.run_by_control_plane?(c),
        reason = reason(e),
        reason != nil do
      %Finding{
        rule_module: __MODULE__,
        scope_key: Health.scope(e),
        project: e.project,
        severity: :warning,
        message: "Cron #{c.name} on #{e.project}: #{reason}",
        metadata: %{"project" => e.project, "cron" => c.name}
      }
    end
  end

  defp reason(%{behind?: true, cron: c}),
    do: "the scheduler has not acted on a due slot for over 5 minutes (cursor #{fmt(c.last_slot_at)})."

  # alert_on_skip: false means a missed slot is expected (e.g. a job that may
  # sleep through maintenance); only the scheduler-behind shape above alerts.
  defp reason(%{cron: %{alert_on_skip: false}}), do: nil

  defp reason(%{runs: runs}) do
    case Enum.reject(runs, &(&1.status in [:running, :skipped_overlap])) do
      [%{status: :skipped_missed} = r | _] ->
        "the slot at #{fmt(r.slot_at)} was missed (scheduler down past it, no catch-up) and nothing has run since."

      _ ->
        nil
    end
  end

  defp fmt(nil), do: "never"
  defp fmt(at), do: DateTime.to_iso8601(at)
end

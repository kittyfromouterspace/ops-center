defmodule OpsCenter.Monitoring.Rules.CronNoReplica do
  @moduledoc """
  B-21: a project cron's newest run found no fresh, HTTP-serving replica, so
  the job did not run at all. This is the alert that answers "every VM of
  the project is down" from the cron's side: the slot is recorded as
  `no_replica`, not silently dropped. Resolves on the next run that reaches
  a replica.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Crons.Health
  alias OpsCenter.Monitoring.Finding

  @impl true
  def runbook_path, do: "cron-no-replica.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2027-01-07 00:00:00Z]

  @impl true
  def remediation,
    do: %{
      owner: :converger,
      action: nil,
      note: "The reconciler restores replicas; the cron runs again on its next slot (or run_cron_now)."
    }

  @impl true
  def remediation_hint do
    "No replica of the project could take the cron request. Check the project first " <>
      "(deployment_status, active_alerts for AllReplicasDown). Once a replica serves, use " <>
      "run_cron_now if the skipped slot matters."
  end

  @impl true
  def evaluate, do: findings(Health.snapshot())

  def findings(entries) do
    for %{cron: %{paused: false} = c} = e <- entries,
        Health.run_by_control_plane?(c),
        [%{status: :no_replica} = last | _] <- [Health.finished(e.runs)] do
      %Finding{
        rule_module: __MODULE__,
        scope_key: Health.scope(e),
        project: e.project,
        severity: :critical,
        message:
          "Cron #{c.name} on #{e.project} did not run at #{DateTime.to_iso8601(last.slot_at)}: " <>
            "no serving replica (none fresh with an observed IP and a passing HTTP check).",
        metadata: %{"project" => e.project, "cron" => c.name}
      }
    end
  end
end

defmodule OpsCenter.Monitoring.Rules.CronFailed do
  @moduledoc """
  B-21: a project cron keeps failing. Fires on the newest finished runs all
  being `failed` or `timeout`: one for a cron that runs hourly or less often,
  three in a row for a more frequent one (a single blip on a five-minute job
  is not worth a page). A success, from the schedule or `run_cron_now`,
  resolves it. Paused crons never alert.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Crons.Health
  alias OpsCenter.Monitoring.Finding

  @impl true
  def runbook_path, do: "cron-failed.md"

  @impl true
  def route, do: :notify

  # Shadow for the first two weeks: the first projects to adopt crons tune
  # their timeouts and schedules before this notifies.
  @impl true
  def shadow_until, do: ~U[2027-01-07 00:00:00Z]

  @impl true
  def remediation,
    do: %{owner: :human, action: nil, note: "The job's own code or its dependencies fail; the project owner fixes it."}

  @impl true
  def remediation_hint do
    "A project cron fails. Read the newest runs with cron_runs (HTTP status, error) and the app's " <>
      "own logs around the slot (get_logs, app_name:<slug>; OpsCenter keeps no response body). 401/403: the secret " <>
      "binding and the app's expected secret differ. Fix the job, then run_cron_now to confirm."
  end

  @impl true
  def evaluate, do: findings(Health.snapshot(), DateTime.utc_now())

  def findings(entries, now) do
    for %{cron: %{paused: false} = c} = e <- entries,
        Health.run_by_control_plane?(c),
        need = if(Health.interval_s(c, now) >= 3600, do: 1, else: 3),
        streak =
          e.runs |> Health.finished() |> Enum.take_while(&(&1.status in [:failed, :timeout])),
        length(streak) >= need do
      [last | _] = streak

      %Finding{
        rule_module: __MODULE__,
        scope_key: Health.scope(e),
        project: e.project,
        severity: :warning,
        message:
          "Cron #{c.name} on #{e.project} failed #{length(streak)} run(s) in a row; last at " <>
            "#{DateTime.to_iso8601(last.slot_at)}: #{last.status}" <>
            if(last.http_status, do: " (HTTP #{last.http_status})", else: "") <>
            if(last.error, do: " — #{last.error}", else: ""),
        metadata: %{
          "project" => e.project,
          "cron" => c.name,
          "consecutive_failures" => length(streak),
          "last_status" => to_string(last.status),
          "http_status" => last.http_status
        }
      }
    end
  end
end

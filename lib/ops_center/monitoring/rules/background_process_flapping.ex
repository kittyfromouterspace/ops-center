defmodule OpsCenter.Monitoring.Rules.BackgroundProcessFlapping do
  @moduledoc """
  B-46: a background process crash-loops. The guest supervisor marks an
  instance flapping after 5 failed runs (non-zero exit, or shorter than
  start_seconds) within 10 minutes and backs off up to 60 s between starts;
  a run that lasts past start_seconds and exits cleanly clears it. A clean
  exit after --max-time/--max-jobs is not a failure.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.BackgroundProcesses.Health
  alias OpsCenter.Monitoring.Finding

  @impl true
  def runbook_path, do: "background-process-down.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2027-01-14 00:00:00Z]

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note: "The process's own command, config or dependencies fail; the project owner fixes it."
    }

  @impl true
  def remediation_hint do
    "A background process restarts in a loop. list_processes shows its last exit code and failure count; the app's " <>
      "own logs (get_logs) say why. Too short a start_seconds for a slow boot also counts as failures."
  end

  @impl true
  def evaluate, do: findings(Health.snapshot(), DateTime.utc_now())

  def findings(entries, _now) do
    for %{state: %{flapping: true} = s, project: slug} <- entries, s.desired > 0 do
      %Finding{
        rule_module: __MODULE__,
        scope_key: "#{slug}:#{s.server_name}:#{s.process_name}",
        project: slug,
        severity: :warning,
        message:
          "Background process #{s.process_name} on #{slug} (#{s.server_name}) is flapping: #{s.failed} failed run(s)" <>
            if(s.last_exit, do: ", last exit #{s.last_exit}", else: ""),
        metadata: %{
          "project" => slug,
          "server" => s.server_name,
          "process" => s.process_name,
          "failed" => s.failed,
          "last_exit" => s.last_exit
        }
      }
    end
  end
end

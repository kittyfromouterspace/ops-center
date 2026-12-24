defmodule OpsCenter.Monitoring.Rules.BackgroundProcessDown do
  @moduledoc """
  B-46: a declared background process runs fewer instances than declared on a
  serving replica for 2 minutes, or its state cannot be read (the host agent
  or the guest supervisor does not answer, or the host agent predates
  background processes), or the state has not been refreshed for 5 minutes
  (the sync itself stopped). One finding per project, server and process.
  Paused processes declare 0 instances and never alert.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.BackgroundProcesses.Health
  alias OpsCenter.Monitoring.Finding

  @grace_s 120
  @stale_s 300

  @impl true
  def runbook_path, do: "background-process-down.md"

  @impl true
  def route, do: :notify

  # Shadow while the first projects move their workers off shim loops.
  @impl true
  def shadow_until, do: ~U[2027-01-14 00:00:00Z]

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note: "Usually the process's own command or config fails; sometimes the host agent is unreachable or too old."
    }

  @impl true
  def remediation_hint do
    "A background process is not running as declared. list_processes shows per server running/declared, " <>
      "supervisor state, restarts, last exit code and the sync's error. host_lacks_process_support: upgrade the host " <>
      "agent. Supervisor down on a fresh VM: the next sync (1 min) installs it. Exits non-zero: read the app's own " <>
      "logs (get_logs); OpsCenter never collects process output."
  end

  @impl true
  def evaluate, do: findings(Health.snapshot(), DateTime.utc_now())

  def findings(entries, now) do
    for %{state: s, project: slug} <- entries,
        s.desired > 0,
        reason = reason(s, now),
        reason != nil do
      %Finding{
        rule_module: __MODULE__,
        scope_key: "#{slug}:#{s.server_name}:#{s.process_name}",
        project: slug,
        severity: :warning,
        message: "Background process #{s.process_name} on #{slug} (#{s.server_name}): #{reason}",
        metadata: %{
          "project" => slug,
          "server" => s.server_name,
          "process" => s.process_name,
          "running" => s.running,
          "desired" => s.desired,
          "supervisor" => to_string(s.supervisor),
          "error" => s.error
        }
      }
    end
  end

  defp reason(s, now) do
    cond do
      (is_nil(s.reported_at) and s.degraded_since) &&
          DateTime.diff(now, s.degraded_since) >= @grace_s ->
        "state unreadable for #{DateTime.diff(now, s.degraded_since)}s#{err(s)}"

      s.reported_at && DateTime.diff(now, s.reported_at) >= @stale_s ->
        "state not refreshed for #{DateTime.diff(now, s.reported_at)}s#{err(s)}"

      s.degraded_since && DateTime.diff(now, s.degraded_since) >= @grace_s ->
        "#{s.running}/#{s.desired} running, supervisor #{s.supervisor}, for #{DateTime.diff(now, s.degraded_since)}s#{err(s)}"

      true ->
        nil
    end
  end

  defp err(%{error: nil}), do: ""
  defp err(%{error: e}), do: " — #{e}"
end

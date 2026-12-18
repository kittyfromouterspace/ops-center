defmodule OpsCenter.LogAnalysis do
  @moduledoc """
  Log analysis diagnostic layer (B-040).

  Runs typed rules against VictoriaLogs to detect hidden problems,
  builds rich stack context around each finding, and persists
  agent-actionable output.

  This is a diagnostic layer, not an alert pipeline. Critical findings
  feed into the alert pipeline; everything else surfaces on `/log-analysis`.
  """
end

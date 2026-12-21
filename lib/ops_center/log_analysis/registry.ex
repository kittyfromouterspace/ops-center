defmodule OpsCenter.LogAnalysis.Registry do
  @moduledoc """
  Single source of truth for the set of log analysis rules.

  Rules are run by `LogAnalysis.Scanner` on a 5-minute cadence. Each
  rule's runbook is validated at boot (same pattern as `Monitoring.Registry`).
  """

  alias OpsCenter.Monitoring.Runbooks

  require Logger

  @rules [
    OpsCenter.LogAnalysis.Rules.CronNotRun,
    OpsCenter.LogAnalysis.Rules.ErrorRateSpike,
    OpsCenter.LogAnalysis.Rules.RepeatedIdenticalErrors,
    OpsCenter.LogAnalysis.Rules.ConnectionFailure,
    # B-2491: per-class transport errors, warning level included.
    OpsCenter.LogAnalysis.Rules.TransportErrorClass,
    # B-5119: host-scoped DNS failure concentration (the resolver-down signal).
    OpsCenter.LogAnalysis.Rules.NxdomainSpike
  ]

  @spec rules() :: [module()]
  def rules, do: @rules

  @spec validate!() :: :ok
  def validate! do
    runbook_dir = Runbooks.dir()

    missing =
      @rules
      |> Enum.reject(&Code.ensure_loaded?/1)
      |> Enum.map(fn mod -> {mod, :not_loaded} end)
      |> Kernel.++(
        @rules
        |> Enum.filter(&Code.ensure_loaded?/1)
        |> Enum.reject(&runbook_exists?(&1, runbook_dir))
        |> Enum.map(fn mod -> {mod, runbook_path_safe(mod)} end)
      )

    case missing do
      [] ->
        Logger.debug("LogAnalysis.Registry: all #{length(@rules)} rules have runbooks")
        :ok

      missing ->
        report_missing(missing)
    end
  end

  # B-2214: a release carries no runbook directory; Runbooks.exists?/2 falls
  # back to the set DocumentSync bakes in at compile time.
  defp runbook_exists?(rule_module, runbook_dir) do
    rule_module |> runbook_path_safe() |> Runbooks.exists?(runbook_dir)
  end

  defp runbook_path_safe(rule_module) do
    if Code.ensure_loaded?(rule_module) and function_exported?(rule_module, :runbook_path, 0) do
      rule_module.runbook_path()
    end
  rescue
    _ -> nil
  end

  defp report_missing(missing) do
    msg =
      "LogAnalysis.Registry: missing runbooks for " <>
        inspect(Enum.map(missing, fn {mod, path} -> {short(mod), path} end))

    if dev_or_test?() do
      raise msg
    else
      Logger.critical(msg)
      :ok
    end
  end

  defp dev_or_test? do
    env = Application.get_env(:ops_center, :env, Mix.env())
    env in [:dev, :test]
  rescue
    _ -> false
  end

  defp short(mod), do: mod |> Module.split() |> List.last()
end

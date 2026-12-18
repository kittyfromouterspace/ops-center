defmodule OpsCenter.LogAnalysis.LogAlertDispatchTest do
  @moduledoc """
  B-1967 — log-analysis escalations must reach the alert board.

  `LogAnalysis.Scanner.submit_alert/2` escalates a LogFinding through the same
  `Monitoring` upsert as the monitoring rules. The Alert's `alert_type` is the
  rule's short name, and the log rules' names were missing from the
  `Alert.alert_type` one_of, so every upsert was rejected with
  `InvalidAttribute` and only a warning was logged (2026-10: hundreds of
  `:error_rate_spike` and `:connection_failure` rejections a week). The
  LogFinding existed; the Alert, the board entry and the notification did not.

  This drives the scanner's exact finding shape through the dispatch and
  asserts an Alert row comes out, for every registered log rule.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.LogAnalysis.Registry
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  # The shape `Scanner.submit_alert/2` builds.
  defp scanner_finding(rule_module) do
    %Finding{
      rule_module: rule_module,
      scope_key: "b1967-test/#{rule_module.rule_name()}",
      severity: :warning,
      message: "test escalation from #{inspect(rule_module)}",
      metadata: %{
        "log_finding_id" => Ecto.UUID.generate(),
        "rule_name" => rule_module.rule_name(),
        "remediation_hint" => "test"
      }
    }
  end

  for rule <- Registry.rules() do
    @rule rule
    test "#{inspect(rule)} escalation becomes an Alert row" do
      Monitoring.dispatch_findings([scanner_finding(@rule)])

      {:ok, alerts} = Alert.active(authorize?: false)

      types =
        alerts
        |> Enum.filter(&String.starts_with?(&1.service_name, "b1967-test/"))
        |> Enum.map(& &1.alert_type)

      assert @rule.rule_name() in types,
             "no Alert for #{inspect(@rule)}: the escalation was dropped (B-1967); got #{inspect(types)}"

      # B-3223: a log-derived alert must never arrive with owner "none".
      {:ok, alert} =
        Alert
        |> Ash.Query.filter(service_name == ^"b1967-test/#{@rule.rule_name()}")
        |> Ash.read_one(authorize?: false)

      refute alert.metadata["remediation"]["owner"] == "none"
      assert is_binary(alert.metadata["remediation"]["note"])
    end
  end
end

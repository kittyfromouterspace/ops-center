defmodule OpsCenter.Monitoring.SituationAuthorityStanddownTest do
  @moduledoc """
  B-2621 switch: when situation notifications are authoritative
  (`config :ops_center, :situation_notifications, :authoritative`), the
  per-alert announce STANDS DOWN — the situation queue ranks, owns and
  notifies instead (P1 page / P2 once / P3+P4 digest). The alerts themselves
  are untouched: they still open, re-fire and resolve; only the interrupt
  moves. Default mode (`:shadow`) keeps the per-alert path fully alive.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertNotification
  alias OpsCenter.Monitoring

  require Ash.Query

  defp finding(service_name) do
    %OpsCenter.Monitoring.Finding{
      rule_module: OpsCenter.Monitoring.Rules.UndeclaredUnit,
      scope_key: service_name,
      severity: :info,
      message: "Undeclared unit falcoctl-artifact-follow.service is running",
      metadata: %{}
    }
  end

  defp alert_for(scope) do
    [authorize?: false]
    |> Alert.active!()
    |> Enum.find(&(&1.service_name =~ scope))
  end

  test "in shadow (default) a firing still announces through the per-alert path" do
    Application.delete_env(:ops_center, :situation_notifications)
    scope = "undeclared-unit-shadow/server#{System.unique_integer([:positive])}"

    :ok = Monitoring.dispatch([finding(scope)])
    alert = alert_for(scope)

    assert alert
    assert alert.notified_at

    assert Ash.count!(Ash.Query.filter(AlertNotification, alert_id == ^alert.id),
             authorize?: false
           ) == 1
  end

  test "in authoritative mode the firing does NOT announce — the situation path owns it" do
    Application.put_env(:ops_center, :situation_notifications, :authoritative)
    on_exit(fn -> Application.delete_env(:ops_center, :situation_notifications) end)

    scope = "undeclared-unit-live/server#{System.unique_integer([:positive])}"

    :ok = Monitoring.dispatch([finding(scope)])
    alert = alert_for(scope)

    assert alert, "the alert still opens — only the interrupt moved"
    assert is_nil(alert.notified_at)

    assert Ash.count!(Ash.Query.filter(AlertNotification, alert_id == ^alert.id),
             authorize?: false
           ) == 0
  end
end

defmodule OpsCenter.Monitoring.AlertAgePreservationTest do
  @moduledoc """
  B-3234 — the age of a problem must survive a resolve→re-fire cycle.

  On 2026-11-25 a one-shot migration stamped `first_failed_at = updated_at`
  across every long-open alert. The fleet-wide pattern (~5226 consecutive
  failures still intact) identifies the migration: a resolve→re-open would
  have reset the counter to 1. This test pins the durable fix — the original
  start lives in its own column and is carried on every subsequent upsert.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rules.UndeclaredUnit

  @old ~U[2026-09-10 08:00:00Z]
  @scope "epmd.service/server4"

  defp finding do
    %Finding{
      rule_module: UndeclaredUnit,
      scope_key: @scope,
      severity: :warning,
      message: "still undeclared",
      metadata: %{}
    }
  end

  defp existing_alert(attrs \\ %{}) do
    Alert.upsert_for_service!(
      Map.merge(
        %{
          service_name: @scope,
          alert_type: :undeclared_unit,
          severity: :warning,
          status: :active,
          message: "undeclared unit",
          first_failed_at: @old,
          notified_at: nil,
          metadata: %{"rule_module" => to_string(UndeclaredUnit)}
        },
        attrs
      ),
      authorize?: false
    )
  end

  defp reload(id), do: Ash.get!(Alert, id, authorize?: false)

  test "a re-fired alert keeps the original first_failed_at" do
    alert = existing_alert()
    {:ok, resolved} = Alert.resolve(alert, authorize?: false)
    assert resolved.status == :resolved

    :ok = Monitoring.dispatch([finding()])

    reopened = reload(alert.id)
    assert reopened.status == :active
    assert reopened.first_failed_at == @old
    assert reopened.original_first_failed_at == @old
  end

  test "a still-firing alert does not drift its age on each tick" do
    alert = existing_alert()

    :ok = Monitoring.dispatch([finding()])
    :ok = Monitoring.dispatch([finding()])

    assert reload(alert.id).first_failed_at == @old
    assert reload(alert.id).original_first_failed_at == @old
  end

  test "a brand new alert records the original start once" do
    :ok = Monitoring.dispatch([finding()])

    [alert] = [authorize?: false] |> Alert.active!() |> Enum.filter(&(&1.service_name == @scope))
    assert %DateTime{} = alert.first_failed_at
    assert alert.original_first_failed_at == alert.first_failed_at
  end
end

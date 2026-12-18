defmodule OpsCenter.Monitoring.DispatchSkipResolutionTest do
  @moduledoc """
  2026-08-27 flap fix — a rule that could not evaluate must not have its
  alerts resolved by absence.

  Observed live at 08:43:07 that morning: a post-swap boot tick ran with the
  DB pool not fully ready, every rule evaluated to `[]`, and `dispatch/1`
  resolved ALL active alerts — which re-fired one minute later, producing a
  recovery notification for every alert on the fleet. Fleet memory names the
  principle: *absence of evidence is not evidence of absence*.

  `dispatch/2`'s `skip_resolution_for:` holds a skipped rule's alerts
  UNTOUCHED (neither upserted nor resolved), while a healthy rule that
  genuinely returns nothing still resolves its alerts the normal way.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Rules.FalcoSilent
  alias OpsCenter.Monitoring.Rules.UndeclaredUnit

  # Same derivation as Monitoring's private alert_type/1: rule module short
  # name, underscored, to atom.
  defp alert_type_for(rule_module) do
    rule_module |> Module.split() |> List.last() |> Macro.underscore() |> String.to_atom()
  end

  defp active_alert(rule_module, service_name) do
    Alert.upsert_for_service!(
      %{
        service_name: service_name,
        alert_type: alert_type_for(rule_module),
        severity: :warning,
        status: :active,
        message: "test alert for #{inspect(rule_module)}",
        # notified_at nil so resolve/1 takes the no-Discord path
        notified_at: nil,
        metadata: %{"rule_module" => to_string(rule_module)}
      },
      authorize?: false
    )
  end

  defp status(alert) do
    Alert
    |> Ash.get!(alert.id, authorize?: false)
    |> Map.get(:status)
  end

  test "a skipped rule's alert is HELD, not resolved, by an empty dispatch" do
    held = active_alert(FalcoSilent, "server1")

    :ok = Monitoring.dispatch([], skip_resolution_for: [FalcoSilent])

    assert status(held) == :active
  end

  test "a healthy rule's absent finding still resolves its alert" do
    clear_me = active_alert(UndeclaredUnit, "epmd.service/server3")

    :ok = Monitoring.dispatch([], skip_resolution_for: [FalcoSilent])

    assert status(clear_me) == :resolved
  end

  test "both held and resolved in one dispatch — the skip is per rule" do
    held = active_alert(FalcoSilent, "server1")
    clear_me = active_alert(UndeclaredUnit, "epmd.service/server3")

    :ok = Monitoring.dispatch([], skip_resolution_for: [FalcoSilent])

    assert status(held) == :active
    assert status(clear_me) == :resolved
  end

  test "an alert whose rule_module is unknown is never skipped (existing semantics)" do
    unknown =
      Alert.upsert_for_service!(
        %{
          service_name: "mystery",
          alert_type: :host_security_warning,
          severity: :warning,
          status: :active,
          message: "unknown module",
          notified_at: nil,
          metadata: %{"rule_module" => "Elixir.OpsCenter.Monitoring.Rules.NoSuchRule"}
        },
        authorize?: false
      )

    # Unknown module → monitoring_managed? is false → the sweep already
    # skips it, skip list or not.
    :ok = Monitoring.dispatch([], skip_resolution_for: [])

    assert status(unknown) == :active
  end
end

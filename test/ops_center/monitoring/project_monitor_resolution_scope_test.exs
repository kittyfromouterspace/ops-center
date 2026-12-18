defmodule OpsCenter.Monitoring.ProjectMonitorResolutionScopeTest do
  @moduledoc """
  B-1415 — a per-project dispatch must not resolve alerts it never evaluated.

  `ProjectMonitor` evaluates only the four per-project rules, for ONE project,
  but `Monitoring.dispatch/2` resolves by absence against the fleet-wide active
  alert set. It used to call `dispatch/1` with no skip list, so a single
  project's finding resolved every unrelated alert on the fleet.

  Most rules re-evaluate on the 60s `MonitoringTick`, so the damage was an
  unread flap. `DepVulnerable` / `DepOutdated` are `job_fired?` — their
  `evaluate/0` returns `[]` by design and the only re-fire paths are the daily
  `DependencyFreshnessCheck` and a new build. One wipe therefore hid every
  advisory for up to 24 hours.

  Observed live on 2026-09-07: all 99 active `dep_vulnerable` alerts resolved
  inside a single one-minute window, roughly half an hour BEFORE the only real
  dependency fix had finished building. The board read zero while ~100
  advisories were still live in the fleet.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.ProjectMonitor
  alias OpsCenter.Monitoring.Registry
  alias OpsCenter.Monitoring.Rules.DepVulnerable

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

  test "the skip list covers every rule ProjectMonitor does not evaluate" do
    skipped = ProjectMonitor.resolution_skip_list()

    # Everything the monitor never evaluates must be held.
    for rule <- Registry.rules() -- Registry.per_project_rules() do
      assert rule in skipped,
             "#{inspect(rule)} is not evaluated by ProjectMonitor but is not in its skip list"
    end

    # Job-fired rules especially: they cannot re-fire on the next tick.
    for rule <- Registry.job_fired_rules() do
      assert rule in skipped, "job-fired #{inspect(rule)} must never be resolved by absence"
    end

    assert DepVulnerable in skipped
  end

  test "a per-project dispatch does not resolve an unrelated dep_vulnerable alert" do
    advisory = active_alert(DepVulnerable, "blog/ash_authentication@4.13.7")

    # Exactly what ProjectMonitor does: dispatch a partial finding list that
    # says nothing about this alert.
    :ok = Monitoring.dispatch([], skip_resolution_for: ProjectMonitor.resolution_skip_list())

    assert status(advisory) == :active,
           "a dependency advisory was resolved by a dispatch that never evaluated it"
  end

  test "without the skip list the same dispatch does resolve it — the bug this locks out" do
    advisory = active_alert(DepVulnerable, "blog/postgrex@0.22.2")

    :ok = Monitoring.dispatch([])

    assert status(advisory) == :resolved,
           "expected the unguarded path to still resolve by absence; if this now passes, " <>
             "dispatch/2 changed and the guard in ProjectMonitor may be redundant"
  end
end

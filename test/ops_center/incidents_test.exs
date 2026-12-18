defmodule OpsCenter.IncidentsTest do
  @moduledoc """
  Hardening edges of the series lifecycle (2026-12-12): ungrouped rows are
  singletons the LiveView can publish, and a recurrence collapse refuses to
  touch an anchor that stopped being one under it.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Incident
  alias OpsCenter.Factory
  alias OpsCenter.Incidents

  @t0 ~U[2026-12-01 10:00:00Z]
  @series "Elixir.OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh|server6"

  defp draft(attrs \\ %{}) do
    alert = Factory.create!(:alert)

    {:ok, incident} =
      Incident.create(
        Map.merge(
          %{
            alert_id: alert.id,
            opened_at: @t0,
            resolved_at: DateTime.shift(@t0, minute: 1),
            mttr_seconds: 60,
            rule_module: "Elixir.OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh",
            scope_key: "server6",
            series_key: @series,
            severity_peak: :warning,
            draft_markdown: "# Incident\n\n## Timeline\n\n- boot",
            project_id: alert.project_id,
            category: :capacity
          },
          attrs
        ),
        authorize?: false
      )

    incident
  end

  test "publishing an ungrouped (nil series_key) draft does not crash" do
    primary =
      draft(%{
        series_key: nil,
        rule_module: nil
      })

    assert {:ok, published, []} =
             Incidents.publish(primary, "# 2026-12-01 — legacy row", %{id: nil, kind: :human})

    assert published.status == :published
    assert published.series_key == nil
  end

  test "collapse refuses when the anchor was unpublished under it" do
    anchor = draft()

    {:ok, published, _siblings} =
      Incidents.publish(anchor, "# Write-up", %{id: nil, kind: :human})

    {:ok, _reverted} = Incidents.unpublish(published)

    alert = Factory.create!(:alert)
    opened_at = DateTime.shift(@t0, day: 1)

    attrs = %{
      alert_id: alert.id,
      opened_at: opened_at,
      resolved_at: DateTime.shift(opened_at, minute: 2),
      mttr_seconds: 120,
      rule_module: anchor.rule_module,
      scope_key: anchor.scope_key,
      series_key: @series,
      severity_peak: :warning,
      project_id: alert.project_id,
      category: :capacity
    }

    assert {:error, {:anchor_moved, "draft"}} = Incidents.collapse_recurrence(published, attrs)
    assert {:ok, nil} = Incidents.episode_for(alert.id, opened_at)
  end
end

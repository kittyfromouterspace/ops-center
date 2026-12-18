defmodule OpsCenter.Monitoring.AlertActiveTest do
  @moduledoc """
  B-491: `Monitoring.alert_active?/1` lets `DispatchWatchdog` key its
  submit/resolve decision on the *persisted* alert instead of a node-local
  `stale?` flag. That is what makes a freshly-promoted monitoring leader
  resolve a `monitoring_dispatch_stale` page a *previous* leader raised —
  the old node-local flag inited to `false` on the new leader, so the page
  stuck after monitoring recovered and had to be cleared by hand.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring

  defp active_alert(type) do
    Alert.upsert_for_service!(
      %{
        service_name: to_string(type),
        alert_type: type,
        severity: :critical,
        status: :active,
        message: "blind",
        # notified_at nil so resolve/1 takes the no-Discord path
        notified_at: nil,
        metadata: %{}
      },
      authorize?: false
    )
  end

  test "true only while an active alert of that type exists" do
    refute Monitoring.alert_active?(:monitoring_dispatch_stale)

    alert = active_alert(:monitoring_dispatch_stale)
    assert Monitoring.alert_active?(:monitoring_dispatch_stale)

    # a different alert_type is unaffected
    refute Monitoring.alert_active?(:reconciler_divergence)

    # once resolved (the path a recovered/promoted leader takes) it is no
    # longer active — the page clears without manual intervention.
    assert :ok = Monitoring.resolve_alert_type(:monitoring_dispatch_stale)
    refute Monitoring.alert_active?(:monitoring_dispatch_stale)
    assert Ash.get!(Alert, alert.id, authorize?: false).status == :resolved
  end
end

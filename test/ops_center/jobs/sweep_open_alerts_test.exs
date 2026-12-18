defmodule OpsCenter.Jobs.SweepOpenAlertsTest do
  @moduledoc """
  The dependency and vendor sweeps resolve what they show to be fixed. They read
  only `:active` alerts, so an acknowledged alert was never resolved, even after
  its advisory was gone or waived (2026-10-21: the cloak and braces waivers
  closed nothing, because every one of those alerts was under a weekly ack).
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Jobs.DependencyFreshnessCheck
  alias OpsCenter.Jobs.VendorArtifactCheck

  test "both sweeps see acknowledged alerts" do
    alert =
      Alert.upsert_for_service!(
        %{
          service_name: "blog/cloak@1.1.4-#{System.unique_integer([:positive])}",
          alert_type: :dep_vulnerable,
          severity: :warning,
          status: :active,
          message: "cloak 1.1.4 has an advisory",
          metadata: %{}
        },
        authorize?: false
      )

    {:ok, _} =
      Alert.acknowledge(
        alert,
        DateTime.shift(DateTime.utc_now(), day: 3),
        %{ack_reason: "weekly re-ack"},
        authorize?: false
      )

    assert alert.id in Enum.map(DependencyFreshnessCheck.open_alerts(), & &1.id)
    assert alert.id in Enum.map(VendorArtifactCheck.open_alerts(), & &1.id)
  end
end

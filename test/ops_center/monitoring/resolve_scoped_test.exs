defmodule OpsCenter.Monitoring.ResolveScopedTest do
  @moduledoc """
  B-134: the `ReconcilerDivergenceDetector` is push-only — it submits
  findings out-of-band (never through the resolving `dispatch/1`), so it
  needs its own scope-aware resolution path. `Monitoring.resolve_scoped/2`
  is that path: it resolves the active divergence alert for one
  `{project, server}` pair when that pair re-agrees, without touching the
  other pairs' alerts (the bug was that all ~13 leaked permanently).
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Rules.ReconcilerDivergence

  # The detector scopes findings by the {project_id, server_id} tuple;
  # `Monitoring.service_name/2` renders a tuple scope via `inspect/1`.
  defp divergence_alert(scope_key) do
    Alert.upsert_for_service!(
      %{
        service_name: inspect(scope_key),
        alert_type: :reconciler_divergence,
        severity: :warning,
        status: :active,
        message: "loop/shadow disagree on #{inspect(scope_key)}",
        # notified_at nil so resolve/1 takes the no-Discord path
        notified_at: nil,
        metadata: %{"rule_module" => to_string(ReconcilerDivergence)}
      },
      authorize?: false
    )
  end

  defp status(id) do
    Alert
    |> Ash.get!(id, authorize?: false)
    |> Map.get(:status)
  end

  test "resolves only the agreeing pair, leaving the other pairs active" do
    keep = {"proj-a", "srv-1"}
    clear = {"proj-b", "srv-2"}

    keep_alert = divergence_alert(keep)
    clear_alert = divergence_alert(clear)

    assert :ok = Monitoring.resolve_scoped(ReconcilerDivergence, [clear])

    assert status(clear_alert.id) == :resolved
    assert status(keep_alert.id) == :active
  end

  test "never touches a different alert_type with a colliding service_name" do
    scope = {"proj-c", "srv-3"}

    divergence = divergence_alert(scope)

    other =
      Alert.upsert_for_service!(
        %{
          service_name: inspect(scope),
          alert_type: :boot_token_stuck,
          severity: :warning,
          status: :active,
          message: "unrelated",
          metadata: %{}
        },
        authorize?: false
      )

    assert :ok = Monitoring.resolve_scoped(ReconcilerDivergence, [scope])

    assert status(divergence.id) == :resolved
    assert status(other.id) == :active
  end

  test "is a no-op for a scope with no active alert and for an empty list" do
    present = {"proj-d", "srv-4"}
    alert = divergence_alert(present)

    # Empty list short-circuits without reading alerts.
    assert :ok = Monitoring.resolve_scoped(ReconcilerDivergence, [])
    # A scope with no matching alert resolves nothing.
    assert :ok = Monitoring.resolve_scoped(ReconcilerDivergence, [{"proj-z", "srv-9"}])

    assert status(alert.id) == :active
  end
end

defmodule OpsCenter.Monitoring.Rules.HostVulnerableTest do
  @moduledoc """
  B-3222 — an ESM-only advisory is a human decision, not an agent apt upgrade.

  The rule-level remediation is `owner: agent, action: apply_host_updates`, but
  an `+esmN` fix cannot be installed by apt. The override must reach the alert
  metadata so the agent's `owned_only` work batch does not pick it up.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Finding
  alias OpsCenter.Monitoring.Rule
  alias OpsCenter.Monitoring.Rules.HostVulnerable

  require Ash.Query

  defp finding(esm?) do
    %Finding{
      rule_module: HostVulnerable,
      scope_key: "host/server4/vm2@1.0-#{esm?}",
      severity: :warning,
      message: "USN-8411-1: vm2 affected",
      metadata: %{"esm_only" => esm?, "package" => "vm2"}
    }
  end

  defp alert_for(f) do
    :ok = Monitoring.dispatch([f])

    {:ok, alert} =
      Alert
      |> Ash.Query.filter(service_name == ^f.scope_key)
      |> Ash.read_one(authorize?: false)

    alert
  end

  test "an ESM-only advisory carries owner human and no action" do
    remediation = alert_for(finding(true)).metadata["remediation"]

    assert remediation["owner"] == "human"
    assert remediation["action"] == nil
    assert remediation["note"] =~ "Ubuntu Pro"
  end

  test "a normal advisory keeps the agent owner" do
    remediation = alert_for(finding(false)).metadata["remediation"]

    assert remediation["owner"] == "agent"
    assert remediation["action"] == "apply_host_updates"
  end

  test "the generic helper prefers a finding-level override over the per-finding decision" do
    r =
      Rule.remediation_metadata_for(HostVulnerable, %{
        metadata: %{"remediation" => %{"owner" => "gap"}}
      })

    assert r["owner"] == "gap"
  end
end

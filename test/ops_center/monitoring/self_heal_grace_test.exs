defmodule OpsCenter.Monitoring.SelfHealGraceTest do
  @moduledoc """
  A firing whose self-heal still has time does not notify.

  2026-10-07..21: 69 of 175 alerts were converger-owned and resolved on their own,
  mostly within a tick or two, and each one still sent a Discord message.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Rules.HostVulnerable
  alias OpsCenter.Monitoring.Rules.ReconcilerDivergence
  alias OpsCenter.Monitoring.Rules.RuleEvaluateTimeout
  alias OpsCenter.Monitoring.Rules.TlsCertificateExpiring

  @now ~U[2026-10-21 12:00:00Z]

  defp alert(owner, age_seconds, severity \\ :warning) do
    %{
      severity: severity,
      first_failed_at: DateTime.shift(@now, second: -age_seconds),
      metadata: %{"remediation" => %{"owner" => owner, "action" => nil, "note" => nil}}
    }
  end

  defp held?(rule, alert), do: Monitoring.in_notify_grace?(alert, Monitoring.notify_grace_seconds(rule, alert), @now)

  test "a fresh converger-owned firing is held" do
    assert held?(ReconcilerDivergence, alert("converger", 0))
    assert held?(ReconcilerDivergence, alert("converger", 4 * 60))
  end

  test "once it outlives the grace, the self-heal has failed and it notifies" do
    refute held?(ReconcilerDivergence, alert("converger", 5 * 60))
    refute held?(ReconcilerDivergence, alert("converger", 3600))
  end

  test "rules owned by anyone else notify at once" do
    for owner <- ["agent", "human", "gap", "none"] do
      refute held?(TlsCertificateExpiring, alert(owner, 0)), owner
    end
  end

  test "a critical finding notifies at once even when a converger owns it" do
    refute held?(ReconcilerDivergence, alert("converger", 0, :critical))
  end

  test "a rule can declare its own grace — one killed tick is not yet a blind rule" do
    assert Monitoring.notify_grace_seconds(RuleEvaluateTimeout, alert("human", 0)) == 300
    assert held?(RuleEvaluateTimeout, alert("human", 60))
    refute held?(RuleEvaluateTimeout, alert("human", 300))
  end

  test "an agent-patched host advisory gets the agent's patch window, unless critical" do
    assert held?(HostVulnerable, alert("agent", 2 * 3600))
    refute held?(HostVulnerable, alert("agent", 3 * 3600))
    refute held?(HostVulnerable, alert("agent", 0, :critical))
  end

  test "an alert without a start time is never held" do
    refute Monitoring.in_notify_grace?(%{severity: :warning}, 300, @now)
  end

  describe "maintenance grace — alerts caused by our own host work" do
    test "the host an alert is about" do
      assert Monitoring.alert_host(%{service_name: "server4", metadata: %{}}) == "server4"

      assert Monitoring.alert_host(%{service_name: "haproxy.service/server5", metadata: %{}}) ==
               "server5"

      assert Monitoring.alert_host(%{service_name: "x", metadata: %{"server_name" => "server7"}}) ==
               "server7"

      assert Monitoring.alert_host(%{service_name: "example_app", metadata: %{}}) == nil

      assert Monitoring.alert_host(%{
               service_name: "other_app/bandit@1.12.5",
               metadata: %{}
             }) == nil
    end

    defp proposal(tool, status, server, opts) do
      %{
        tool_name: tool,
        status: status,
        tool_args: %{"server" => server},
        executed_at: opts[:executed_at],
        approved_at: opts[:approved_at]
      }
    end

    test "hosts a maintenance action touched recently" do
      ps = [
        proposal("apply_host_updates", :executed, "server5", executed_at: DateTime.shift(@now, minute: -2)),
        proposal("restart_host_unit", :executed, "server4", executed_at: DateTime.shift(@now, hour: -1)),
        proposal("reboot_host", :executing, "server3", approved_at: DateTime.shift(@now, minute: -30)),
        proposal("reboot_host", :executing, "server6", approved_at: DateTime.shift(@now, hour: -2)),
        proposal("recycle_vm", :executed, "server7", executed_at: @now),
        proposal("apply_host_updates", :failed, "server7", executed_at: @now)
      ]

      assert ps |> Monitoring.recently_maintained_hosts(@now) |> Enum.sort() == [
               "server3",
               "server5"
             ]
    end
  end
end

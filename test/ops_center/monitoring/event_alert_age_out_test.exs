defmodule OpsCenter.Monitoring.EventAlertAgeOutTest do
  @moduledoc """
  B-1062 — an alert that describes an INSTANT has to be able to close.

  A state-shaped rule closes its alert by ceasing to return the finding. An
  event-sourced rule never returns findings at all (they are submitted
  out-of-band when something happens), so before this it could only ever open
  one. Four `host_security_warning` rows from a single operator `grep` of
  /etc/sudoers on 2026-08-10 were still active 23 h later, and were half the
  active-alert queue.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring
  alias OpsCenter.Monitoring.Rules.HostSecurityWarning
  alias OpsCenter.Monitoring.Rules.HostUnexpectedProcess

  @now ~U[2026-08-11 10:00:00Z]

  defp alert(rule_module, updated_at) do
    %{
      service_name: "server4",
      alert_type: :host_security_warning,
      updated_at: updated_at,
      metadata: %{"rule_module" => to_string(rule_module)}
    }
  end

  describe "aged_out?/2" do
    test "an event alert past its TTL ages out" do
      # 4h TTL; last event 5h ago.
      stale = alert(HostSecurityWarning, DateTime.shift(@now, hour: -5))

      assert {:aged_out, ttl} = Monitoring.aged_out?(stale, @now)
      assert ttl == to_timeout(hour: 4)
    end

    test "an event alert inside its TTL is kept" do
      fresh = alert(HostSecurityWarning, DateTime.shift(@now, hour: -3))
      assert Monitoring.aged_out?(fresh, @now) == :keep
    end

    test "a recurrence restarts the clock, so a repeating event holds the queue" do
      # `updated_at` is bumped by every upsert, so an event that keeps happening
      # keeps its alert open indefinitely — which is the point. Only silence ages
      # one out.
      recurring = alert(HostSecurityWarning, DateTime.shift(@now, minute: -1))
      assert Monitoring.aged_out?(recurring, @now) == :keep
    end

    test "a state-shaped rule is never aged out, however old" do
      # HostUnexpectedProcess is re-reported by PeriodicScanner every 60 s, so
      # its alert closes the normal way. Aging it out would resolve a condition
      # that is still true.
      ancient = alert(HostUnexpectedProcess, ~U[2026-01-01 00:00:00Z])
      assert Monitoring.aged_out?(ancient, @now) == :keep
    end

    test "an unknown rule module is kept, not closed" do
      unknown = %{
        service_name: "server4",
        alert_type: :whatever,
        updated_at: ~U[2020-01-01 00:00:00Z],
        metadata: %{"rule_module" => "Elixir.OpsCenter.Monitoring.Rules.NoSuchRuleAtAll"}
      }

      assert Monitoring.aged_out?(unknown, @now) == :keep
    end

    test "an alert with no rule_module or no updated_at is kept" do
      assert Monitoring.aged_out?(%{metadata: %{}, updated_at: nil}, @now) == :keep
      assert Monitoring.aged_out?(%{metadata: %{}}, @now) == :keep

      assert Monitoring.aged_out?(
               %{metadata: %{"rule_module" => to_string(HostSecurityWarning)}, updated_at: nil},
               @now
             ) == :keep
    end

    test "the boundary is exclusive — exactly at the TTL is not yet stale" do
      at_ttl = alert(HostSecurityWarning, DateTime.shift(@now, hour: -4))
      assert Monitoring.aged_out?(at_ttl, @now) == :keep
    end
  end

  describe "the declaration itself" do
    test "HostSecurityWarning declares a TTL because it cannot resolve itself" do
      # evaluate/0 returning [] is the whole reason: there is no condition for a
      # later tick to re-check, and the rule is deliberately absent from the
      # Registry, so the dispatch sweep skips it too.
      assert HostSecurityWarning.evaluate() == []
      assert is_integer(HostSecurityWarning.event_ttl_ms())
      refute HostSecurityWarning in OpsCenter.Monitoring.Registry.rules()
    end

    test "rules default to no TTL — state-shaped is the norm" do
      assert HostUnexpectedProcess.event_ttl_ms() == nil
    end
  end
end

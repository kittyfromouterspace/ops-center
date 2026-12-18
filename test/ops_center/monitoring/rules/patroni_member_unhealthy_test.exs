defmodule OpsCenter.Monitoring.Rules.PatroniMemberUnhealthyTest do
  @moduledoc "B-358: silent-HA-hole detection for absent / non-streaming Patroni followers."
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.PatroniMemberUnhealthy, as: Rule

  defp member(name, role, state, opts \\ []) do
    %{
      "member" => name,
      "role" => role,
      "state" => state,
      "host" => "10.80.0.1",
      "timeline" => 3,
      "lag" => Keyword.get(opts, :lag, 0),
      "leader" => role == "leader",
      "nofailover" => Keyword.get(opts, :nofailover, false),
      "nosync" => Keyword.get(opts, :nosync, false),
      "noloadbalance" => Keyword.get(opts, :noloadbalance, false)
    }
  end

  defp severities(findings), do: Enum.map(findings, & &1.severity)

  describe "findings_for/1 — healthy clusters" do
    test "leader + an eligible streaming replica → no findings" do
      members = [
        member("server5", "leader", "running"),
        member("server4", "replica", "streaming"),
        member("server3", "replica", "streaming", nofailover: true)
      ]

      assert Rule.findings_for(members) == []
    end
  end

  describe "findings_for/1 — cannot auto-fail-over (the server4 incident)" do
    test "leader present but only a nofailover replica streaming → critical" do
      # Exactly the 2026-06-22 state: server4 absent, server3 nofailover.
      members = [
        member("server5", "leader", "running"),
        member("server3", "replica", "streaming", nofailover: true)
      ]

      findings = Rule.findings_for(members)

      assert [%{severity: :critical} = f] = findings
      assert f.scope_key == nil
      assert f.message =~ "cannot auto-fail-over"
    end

    test "no leader at all → no cannot-failover finding (that's PatroniLeaderAbsent's job)" do
      members = [member("server3", "replica", "streaming", nofailover: true)]
      refute Enum.any?(Rule.findings_for(members), &(&1.severity == :critical))
    end
  end

  describe "findings_for/1 — degraded / lagging members (warnings)" do
    test "a replica stuck in creating replica → warning, redundancy still holds via the other" do
      members = [
        member("server5", "leader", "running"),
        member("server4", "replica", "creating replica"),
        member("server3", "replica", "streaming")
      ]

      findings = Rule.findings_for(members)

      # server3 keeps us failover-capable (no critical); server4 warns.
      assert severities(findings) == [:warning]
      assert [%{scope_key: "member:server4"} = f] = findings
      assert f.message =~ "creating replica"
    end

    test "a streaming replica lagging past the threshold → warning" do
      members = [
        member("server5", "leader", "running"),
        member("server4", "replica", "streaming", lag: 250_000_000),
        member("server3", "replica", "streaming")
      ]

      assert [%{severity: :warning, scope_key: "lag:server4"}] = Rule.findings_for(members)
    end
  end

  describe "findings_for/1 — expected member absent (opt-in)" do
    test "warns on a configured member missing from the cluster" do
      Application.put_env(:ops_center, :patroni_expected_members, [
        "server3",
        "server4",
        "server5"
      ])

      on_exit(fn -> Application.delete_env(:ops_center, :patroni_expected_members) end)

      members = [
        member("server5", "leader", "running"),
        member("server4", "replica", "streaming")
      ]

      findings = Rule.findings_for(members)
      absent = Enum.filter(findings, &(&1.scope_key == "absent:server3"))

      assert [%{severity: :warning, message: msg}] = absent
      assert msg =~ "server3 is absent"
    end

    test "no expected-member warnings when the config is unset" do
      members = [
        member("server5", "leader", "running"),
        member("server4", "replica", "streaming")
      ]

      refute Enum.any?(
               Rule.findings_for(members),
               &String.starts_with?(&1.scope_key || "", "absent:")
             )
    end
  end

  describe "evaluate/0 — REST unreachable" do
    test "emits a warning (not an empty list) so a blip is visible, never resolving real alerts" do
      Application.put_env(:ops_center, :patroni_rest_endpoints, [])
      on_exit(fn -> Application.delete_env(:ops_center, :patroni_rest_endpoints) end)

      assert [%{severity: :warning, scope_key: "patroni-rest"} = f] = Rule.evaluate()
      assert f.message =~ "Could not read Patroni topology"
    end
  end

  test "ships in shadow (does not page yet)" do
    assert Rule.route() == :page
    assert Rule.shadow_until()
  end

  describe "divergence_findings/1 (B-446)" do
    test "divergent member views warn even when the selected view is healthy" do
      view = %{
        members: [],
        divergent: true,
        views: %{
          "10.80.4.1" => "server3=replica/streaming, server4=replica/streaming, server5=leader/running",
          "10.80.5.1" => "server3=replica/streaming, server5=leader/running"
        }
      }

      assert [f] = Rule.divergence_findings(view)
      assert f.severity == :warning
      assert f.scope_key == "divergent-views"
      assert f.message =~ "disagree"
      assert f.message =~ "10.80.4.1"
    end

    test "an agreeing cluster produces no divergence finding" do
      assert Rule.divergence_findings(%{members: [], divergent: false}) == []
    end
  end

  describe "B-2525 majority_absent_findings/1" do
    test "the member the majority dropped is named, with the leader and vote count" do
      view = %{
        quorum: %{
          leader: "server4",
          leader_votes: 2,
          need: 2,
          voters: 3,
          confirmed_members: ["server3", "server4"],
          absent_members: ["server5"]
        }
      }

      assert [f] = Rule.majority_absent_findings(view)
      assert f.scope_key == "absent:server5"
      assert f.severity == :warning
      assert f.message =~ "server5 is absent from the majority view"
      assert f.message =~ "systemctl restart patroni"
    end

    test "no verdict or nobody absent produces nothing" do
      assert Rule.majority_absent_findings(%{quorum: nil}) == []
      assert Rule.majority_absent_findings(%{quorum: %{absent_members: []}}) == []
    end
  end
end

defmodule OpsCenter.Monitoring.Rules.HostSilentTest do
  @moduledoc """
  B-1063 — the page nobody owned: a host that stopped talking.

  The cases below are the 2026-09-03 server4 outage in miniature. The one that
  matters most is `guest heartbeats do not rescue a dead host`: for the whole
  3.5 hours, server4's blog/ops_center/app_c replicas kept reporting `health: ok`
  from *inside* the wedged box, which is precisely why every replica-shaped
  signal stayed green. This rule consults only the two HOST-daemon channels, and
  that has to stay true.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.HostSilent

  @now ~U[2026-09-03 08:00:00Z]
  @fresh ~U[2026-09-03 07:59:00Z]
  # Past the 600s threshold — server4's host_facts were 2h55m stale by the end.
  @silent ~U[2026-09-03 05:15:48Z]
  # Stale, but inside the threshold: a couple of missed ticks, not an outage.
  @recent ~U[2026-09-03 07:55:00Z]

  defp server(name, status \\ :online), do: %{id: "id-#{name}", name: name, status: status}
  defp fact(name, collected_at), do: %{server_name: name, collected_at: collected_at}
  defp heartbeats(pairs), do: Map.new(pairs, fn {name, ts} -> {"id-#{name}", ts} end)

  describe "both channels silent" do
    test "pages when host_facts and the fusebox heartbeat have both gone quiet" do
      [f] =
        HostSilent.findings(
          [fact("server4", @silent)],
          [server("server4")],
          heartbeats([{"server4", @silent}]),
          @now
        )

      assert f.scope_key == "server4"
      assert f.severity == :critical
      assert f.message =~ "silent on every host-daemon channel"
      assert f.metadata["host_facts_age_s"] > 600
    end

    test "a channel that never reported counts as silent" do
      [f] =
        HostSilent.findings(
          [fact("server4", @silent)],
          [server("server4")],
          %{},
          @now
        )

      assert f.metadata["fusebox_heartbeat_age_s"] == nil
      assert f.message =~ "never reported"
    end
  end

  describe "what must NOT page" do
    test "a healthy host is silent about nothing" do
      assert HostSilent.findings(
               [fact("server5", @fresh)],
               [server("server5")],
               heartbeats([{"server5", @fresh}]),
               @now
             ) == []
    end

    test "one dead channel alone is drift, not a page" do
      # server4's host_facts froze at 05:15 while its heartbeat ran until 07:02.
      # Requiring BOTH is what keeps a single broken pump off the phone.
      assert HostSilent.findings(
               [fact("server4", @silent)],
               [server("server4")],
               heartbeats([{"server4", @fresh}]),
               @now
             ) == []
    end

    test "a few missed ticks are not an outage" do
      assert HostSilent.findings(
               [fact("server4", @recent)],
               [server("server4")],
               heartbeats([{"server4", @recent}]),
               @now
             ) == []
    end

    test "guest heartbeats do not rescue a dead host" do
      # The regression guard. Guest VMs on a wedged host keep heart-beating; if
      # this rule ever starts reading ReplicaState rows other than the fusebox
      # project's, server4 goes quiet again and nothing says so.
      assert [_] =
               HostSilent.findings(
                 [fact("server4", @silent)],
                 [server("server4")],
                 heartbeats([{"server4", @silent}]),
                 @now
               )
    end

    test "operator-parked hosts are skipped" do
      for status <- [:offline, :maintenance] do
        assert HostSilent.findings(
                 [fact("server1", @silent)],
                 [server("server1", status)],
                 %{},
                 @now
               ) == [],
               "#{status} must not page"
      end
    end

    test "a draining host is still expected to report" do
      # Draining is not parked: going silent mid-vacate is exactly when you want
      # to know, and it is also when nobody is watching.
      assert [_] =
               HostSilent.findings(
                 [fact("server4", @silent)],
                 [server("server4", :draining)],
                 %{},
                 @now
               )
    end

    test "a host with no Server row is unknown, not silent" do
      assert HostSilent.findings([fact("ghost", @silent)], [], %{}, @now) == []
    end

    test "a server that has never reported host_facts is not evaluated" do
      # Enrolment is by observation. No HostFact row, no finding — otherwise
      # every newly-added inventory entry pages before it is provisioned.
      assert HostSilent.findings([], [server("server8")], %{}, @now) == []
    end
  end

  describe "fleet-wide safety" do
    test "each silent host produces exactly one finding, scoped to itself" do
      findings =
        HostSilent.findings(
          [fact("server4", @silent), fact("server6", @silent), fact("server5", @fresh)],
          [server("server4"), server("server6"), server("server5")],
          heartbeats([{"server4", @silent}, {"server6", @silent}, {"server5", @fresh}]),
          @now
        )

      assert findings |> Enum.map(& &1.scope_key) |> Enum.sort() == ["server4", "server6"]
    end
  end
end

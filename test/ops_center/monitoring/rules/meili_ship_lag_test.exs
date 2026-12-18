defmodule OpsCenter.Monitoring.Rules.MeiliShipLagTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MeiliShipLag, as: Rule

  # The transport's force-ship budget as PRODUCTION sets it (30 min), not the
  # module's 2 h default — the thresholds are multiples of this, so testing
  # against the default would validate a rule nobody runs. At 30 min the
  # multiples give warn 2 h / critical 6 h.
  @budget to_timeout(minute: 30)

  # Real high-water marks from the 2026-07-31 incident, ms-epoch.
  @build_hwm 1_785_486_842_080
  @server4_hwm 1_785_465_722_343
  @server5_hwm 1_785_483_002_108

  defp now, do: ~U[2026-07-31 08:34:00Z]

  defp build(hwm \\ @build_hwm, attrs \\ []) do
    Map.merge(
      %{
        server_name: "server7",
        collected_at: now(),
        meili: %{"newest_hwm" => hwm && Integer.to_string(hwm)},
        meili_recv_newest_hwm: nil
      },
      Map.new(attrs)
    )
  end

  defp serving(name, hwm, attrs \\ []) do
    Map.merge(
      %{
        server_name: name,
        collected_at: now(),
        meili: %{},
        meili_recv_newest_hwm: hwm && Integer.to_string(hwm)
      },
      Map.new(attrs)
    )
  end

  defp run(rows), do: Rule.findings_for(rows, "server7", @budget, now())

  describe "the 2026-07-31 incident (regression)" do
    test "server4 frozen 5.3h behind fires; server5 keeping up stays silent" do
      assert [f] =
               run([build(), serving("server4", @server4_hwm), serving("server5", @server5_hwm)])

      assert f.scope_key == "server4"
      assert f.severity == :warning
      assert f.message =~ "server4"
      assert f.metadata["lag_hours"] == 5.9
      assert f.metadata["build_server"] == "server7"
    end

    test "the message says the stale host is still being routed to" do
      assert [f] = run([build(), serving("server4", @server4_hwm)])
      assert f.message =~ "HAProxy is still routing to it"
    end

    test "server5's 1.1h lag is inside the budget — a normal ~32min cadence is not an alert" do
      assert run([build(), serving("server5", @server5_hwm)]) == []
    end

    test "REGRESSION: a host one cycle behind is healthy, not an alert" do
      # Caught in shadow on the day this shipped. The first cut warned at 1x the
      # budget, treating it as a ceiling on lag rather than the point at which a
      # ship is FORCED. Forcing still costs a cycle and the builder cuts every
      # ~32 min, so this is what normal looks like — server5 was 0.5h behind and
      # completely current. Thresholds must clear one full cycle.
      one_cycle_behind = @build_hwm - to_timeout(minute: 32)
      assert run([build(), serving("server5", one_cycle_behind)]) == []

      # Two cycles is still healthy; the warn boundary is 2h.
      assert run([build(), serving("server5", @build_hwm - to_timeout(minute: 64))]) == []
    end

    test "escalates to critical past 3x the budget (6h)" do
      # Same host four hours later, had it not been fixed.
      later = @build_hwm + to_timeout(hour: 4)
      assert [%{severity: :critical}] = run([build(later), serving("server4", @server4_hwm)])
    end
  end

  describe "the blind spot this exists to cover" do
    test "fires even though received == adopted (MeiliActivationLag reads ZERO here)" do
      # server4 had adopted 100% of what it received all through the incident.
      # This rule never consults adopted_hwm, which is the entire point.
      assert [%{scope_key: "server4"}] = run([build(), serving("server4", @server4_hwm)])
    end

    test "needs no error to be reported — it is silent about causes" do
      # No transport result, no send error, nothing but two high-water marks.
      assert [_] = run([build(), serving("server4", @server4_hwm)])
    end
  end

  describe "quiet by construction" do
    test "no build host fact → nothing to be behind of" do
      assert run([serving("server4", @server4_hwm)]) == []
    end

    test "build host reports no newest_hwm" do
      assert run([build(nil), serving("server4", @server4_hwm)]) == []
    end

    test "a serving host with no recv base is not a transport target" do
      assert run([build(), serving("server6", nil)]) == []
    end

    test "the build host never reports lag against itself" do
      rows = [Map.put(build(), :meili_recv_newest_hwm, Integer.to_string(@server4_hwm))]
      assert run(rows) == []
    end

    test "a stale fact cannot drive an alert off a frozen hwm" do
      stale = serving("server4", @server4_hwm, collected_at: DateTime.shift(now(), minute: -30))
      assert run([build(), stale]) == []
    end

    test "a stale BUILD fact suppresses the whole rule" do
      assert run([
               build(@build_hwm, collected_at: DateTime.shift(now(), minute: -30)),
               serving("server4", @server4_hwm)
             ]) ==
               []
    end

    test "non-numeric hwms are unmeasurable, never guessed" do
      assert run([
               build(),
               "server4" |> serving(nil) |> Map.put(:meili_recv_newest_hwm, "meili-init")
             ]) == []
    end

    test "a receiver AHEAD of the builder clamps to zero rather than going negative" do
      assert run([build(@server4_hwm), serving("server4", @build_hwm)]) == []
    end

    test "empty input" do
      assert run([]) == []
    end

    test "a zero/invalid budget disables rather than divides by it" do
      assert Rule.findings_for([build(), serving("server4", @server4_hwm)], "server7", 0, now()) ==
               []
    end
  end

  describe "rule metadata" do
    test "notify route, runbook, shadow window" do
      assert Rule.route() == :notify
      assert Rule.runbook_path() == "meili-auto-sync.md"
      assert Rule.slo_id() == nil
      assert %DateTime{} = Rule.shadow_until()
    end

    test "the hint points at the receiver's free space, not at relaxing the guard" do
      hint = Rule.remediation_hint()
      assert hint =~ "RECEIVER"
      assert hint =~ "B-767"
      assert hint =~ "self-sustaining"
    end
  end
end

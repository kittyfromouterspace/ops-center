defmodule OpsCenter.Domain.AppReachabilityTest do
  @moduledoc "B-38: is a replica's app reachable, from the app heartbeat and the host probe."
  use ExUnit.Case, async: true

  alias OpsCenter.Domain.AppReachability

  @now ~U[2026-12-23 12:00:00Z]

  defp ago(s), do: DateTime.shift(@now, second: -s)

  defp replica(opts),
    do: %{app_last_heartbeat_at: opts[:hb], app_probe_status: opts[:probe], app_probe_at: opts[:probe_at]}

  test "a fresh app heartbeat is reachable, whatever the probe says" do
    assert AppReachability.reachable(replica(hb: ago(10), probe: "no_ip", probe_at: ago(5)), @now) ==
             true
  end

  test "a fresh ok probe is reachable without an app heartbeat" do
    assert AppReachability.reachable(replica(probe: "ok", probe_at: ago(30)), @now) == true
  end

  for probe <- ~w(no_ip unreachable http_error) do
    test "a fresh #{probe} probe with no fresh heartbeat is unreachable" do
      assert AppReachability.reachable(replica(probe: unquote(probe), probe_at: ago(30)), @now) ==
               false

      assert AppReachability.reachable(
               replica(hb: ago(900), probe: unquote(probe), probe_at: ago(30)),
               @now
             ) == false
    end
  end

  test "no fresh evidence either way is nil" do
    assert AppReachability.reachable(replica([]), @now) == nil
    assert AppReachability.reachable(replica(probe: "no_ip", probe_at: ago(181)), @now) == nil
    assert AppReachability.reachable(replica(hb: ago(301)), @now) == nil
  end

  test "freshness boundaries: 300 s for the heartbeat, 180 s for the probe" do
    assert AppReachability.reachable(replica(hb: ago(300)), @now) == true
    assert AppReachability.reachable(replica(probe: "ok", probe_at: ago(180)), @now) == true
    assert AppReachability.reachable(replica(probe: "ok", probe_at: ago(181)), @now) == nil
  end

  test "missing keys read as no evidence" do
    assert AppReachability.reachable(%{}, @now) == nil
  end
end

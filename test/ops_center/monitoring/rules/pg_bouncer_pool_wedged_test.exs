defmodule OpsCenter.Monitoring.Rules.PgBouncerPoolWedgedTest do
  @moduledoc "B-2252 — the rule's findings from an observed leader view."
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.PgBouncerPoolWedged

  defp observed(counts, expected, visible? \\ true) do
    %{visible?: visible?, leader: "server5", counts: counts, expected: MapSet.new(expected)}
  end

  test "a wedged host yields one critical finding scoped to it" do
    obs =
      observed(%{{"example_app", "server5"} => 59, {"example_app", "server6"} => 50}, [
        {"example_app", "server4"}
      ])

    assert [f] = PgBouncerPoolWedged.findings(obs)
    assert f.scope_key == "pgbouncer_pool:server4"
    assert f.severity == :critical
    assert f.metadata["databases"] == ["example_app"]
    assert f.metadata["peer_backends"] == %{"example_app" => 109}
    refute f.metadata["fleet_wide"]
    assert f.message =~ "server4"
    assert f.metadata["recommended_action"] =~ "restart pgbouncer on server4"
  end

  test "healthy pools yield nothing" do
    obs =
      observed(%{{"example_app", "server4"} => 31, {"example_app", "server5"} => 25}, [
        {"example_app", "server4"}
      ])

    assert PgBouncerPoolWedged.findings(obs) == []
  end

  test "a blind role raises the visibility finding instead of reading quiet" do
    # Without pg_read_all_stats every client_addr is NULL: the counts are empty
    # and every host would otherwise look wedged — or, worse, the rule would
    # look like a healthy silent one. B-2252 measured exactly this blindness.
    assert [f] = PgBouncerPoolWedged.findings(observed(%{}, [{"example_app", "server4"}], false))
    assert f.scope_key == "pgbouncer_pool:visibility"
    assert f.severity == :warning
    assert f.message =~ "pg_read_all_stats"
  end

  test "fleet-wide wedges are reported but point at the leader, not at restarting poolers" do
    obs =
      observed(%{{"example_app", "server7"} => 50}, [
        {"example_app", "server4"},
        {"example_app", "server5"}
      ])

    findings = PgBouncerPoolWedged.findings(obs)
    assert length(findings) == 2
    assert Enum.all?(findings, & &1.metadata["fleet_wide"])
    assert Enum.all?(findings, &(&1.metadata["recommended_action"] =~ "check the leader"))
  end

  test "declares converger ownership and a runbook that exists" do
    assert PgBouncerPoolWedged.remediation().owner == :converger
    assert File.exists?(Path.join("infrastructure/runbooks", PgBouncerPoolWedged.runbook_path()))
  end
end

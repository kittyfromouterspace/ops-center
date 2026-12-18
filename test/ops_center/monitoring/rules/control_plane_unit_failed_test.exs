defmodule OpsCenter.Monitoring.Rules.ControlPlaneUnitFailedTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.ControlPlaneUnitFailed, as: Rule

  defp hf(fields) do
    Map.merge(
      %{server_name: "server6", failed_units: [], services: %{}},
      Map.new(fields)
    )
  end

  describe "finding_for/1" do
    test "quiet when no unit is failed" do
      assert Rule.finding_for(hf([])) == []
    end

    test "quiet when failed_units is missing entirely (older host_facts row)" do
      assert Rule.finding_for(%{server_name: "server6"}) == []
    end

    test "B-698: a failed haproxy on a build host is critical and names the host" do
      # The exact condition that went unseen for a week.
      assert [f] = Rule.finding_for(hf(failed_units: ["haproxy.service"]))

      assert f.severity == :critical
      assert f.scope_key == "server6"
      assert f.message =~ "CONTROL-PLANE"
      assert f.message =~ "haproxy.service"
      assert f.metadata["critical_units"] == ["haproxy.service"]
    end

    test "a non-control-plane unit is only a warning" do
      assert [f] = Rule.finding_for(hf(failed_units: ["falco.service"]))

      assert f.severity == :warning
      assert f.message =~ "failed or stopped"
      assert f.metadata["critical_units"] == []
    end

    test "a mixed set is critical and mentions both the critical and the rest" do
      assert [f] =
               Rule.finding_for(hf(failed_units: ["falco.service", "pgbouncer.service"]))

      assert f.severity == :critical
      assert f.message =~ "pgbouncer.service"
      assert f.message =~ "also: falco.service"
    end

    test "one finding per host, carrying every failed unit" do
      units = ["haproxy.service", "fusebox.service"]
      assert [f] = Rule.finding_for(hf(failed_units: units))
      assert f.metadata["failed_units"] == units
    end

    test "passes through the per-unit states for triage" do
      row =
        hf(
          failed_units: ["haproxy.service"],
          services: %{"units" => %{"haproxy.service" => "failed", "fusebox.service" => "active"}}
        )

      assert [f] = Rule.finding_for(row)
      assert f.metadata["unit_states"]["haproxy.service"] == "failed"
    end
  end

  describe "B-698 box 3: control-plane hairpin" do
    test "a hairpin that did not answer is critical even with every unit active" do
      # haproxy can be `active` while the frontend is unbound or every backend is
      # down — unit state alone cannot prove the path works.
      row =
        hf(
          failed_units: [],
          edge_healthy: false,
          control_plane_edge: %{"ip" => "172.20.6.1", "port" => 443, "answered" => false}
        )

      assert [f] = Rule.finding_for(row)
      assert f.severity == :critical
      assert f.message =~ "HAIRPIN DOWN"
      assert f.message =~ "172.20.6.1:443"
      assert f.message =~ "lost"
    end

    test "an UNKNOWN hairpin (older fusebox, no probe) stays quiet" do
      # nil must never read as a failure, or every pre-upgrade host alerts.
      assert Rule.finding_for(hf(failed_units: [], edge_healthy: nil)) == []
      assert Rule.finding_for(hf(failed_units: [])) == []
    end

    test "a healthy hairpin does not fire" do
      assert Rule.finding_for(hf(failed_units: [], edge_healthy: true)) == []
    end

    test "hairpin down leads the message but still names failed units" do
      row = hf(failed_units: ["haproxy.service"], edge_healthy: false)

      assert [f] = Rule.finding_for(row)
      assert f.message =~ "HAIRPIN DOWN"
      assert f.message =~ "haproxy.service"
      assert f.metadata["edge_healthy"] == false
    end

    test "a healthy hairpin does not mask a failed unit" do
      row = hf(failed_units: ["haproxy.service"], edge_healthy: true)

      assert [f] = Rule.finding_for(row)
      assert f.severity == :critical
      assert f.message =~ "CONTROL-PLANE unit(s) down"
      refute f.message =~ "HAIRPIN"
    end
  end

  describe "rule metadata" do
    test "notify route with a runbook" do
      assert Rule.route() == :notify
      assert Rule.runbook_path() == "control-plane-unit-failed.md"
    end
  end

  describe "drop_gated_meili/2 (planned Meili downtime)" do
    test "a gated host's stopped meilisearch.service is not a failed unit" do
      row = hf(server_name: "server5", failed_units: ["meilisearch.service"])
      assert row |> Rule.drop_gated_meili(MapSet.new(["server5"])) |> Rule.finding_for() == []
    end

    test "other failed units on a gated host still fire" do
      row = hf(server_name: "server5", failed_units: ["meilisearch.service", "falco.service"])
      assert [f] = row |> Rule.drop_gated_meili(MapSet.new(["server5"])) |> Rule.finding_for()
      assert f.metadata["failed_units"] == ["falco.service"]
    end

    test "an ungated host keeps meilisearch.service" do
      row = hf(server_name: "server4", failed_units: ["meilisearch.service"])
      assert [_] = row |> Rule.drop_gated_meili(MapSet.new(["server5"])) |> Rule.finding_for()
    end
  end
end

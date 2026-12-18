defmodule OpsCenter.LogAnalysis.Rules.HostsRecordedTest do
  @moduledoc """
  B-2618: error_rate_spike, repeated_identical_errors and connection_failure
  record the replicas their lines came from (metadata.hosts), so a one-VM
  problem names that server instead of every host the project runs on.

  Shape from prod 2026-11-08 ~10:30Z: a example_app error_rate_spike (20.3x)
  whose lines all came from server7's VM 172.20.7.41 coloured server4-7.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.LogAnalysis.Rules.ConnectionFailure
  alias OpsCenter.LogAnalysis.Rules.ErrorRateSpike
  alias OpsCenter.LogAnalysis.Rules.RepeatedIdenticalErrors
  alias OpsCenter.MissionControl.FleetMap

  @vm7 "example_app@172.20.7.41"
  @vm4 "example_app@172.20.4.163"

  # Every app line reaches VictoriaLogs twice: from the app shipper with the
  # node form, and via host syslog with the bare IP.
  defp lines(n, host, msg, ago_s \\ 30) do
    t = DateTime.utc_now() |> DateTime.shift(second: -ago_s) |> DateTime.to_iso8601()
    ip = host |> String.split("@") |> List.last()

    for i <- 1..n, form <- [host, ip] do
      %{"_time" => t, "service" => "example_app", "_msg" => "#{msg} #{i}", "host" => form}
    end
  end

  test "error_rate_spike: a spike from one VM records exactly that host" do
    [finding] = ErrorRateSpike.detect(lines(60, @vm7, "merge spill_full"))
    assert finding.severity == :critical
    assert finding.metadata["hosts"] == [@vm7]
  end

  test "repeated_identical_errors and connection_failure record every replica that saw it" do
    entries =
      for host <- [@vm7, @vm4], _ <- 1..6 do
        %{"service" => "example_app", "_msg" => "Postgrex timeout", "host" => host}
      end

    assert [%{metadata: %{"hosts" => [@vm4, @vm7]}}] = RepeatedIdenticalErrors.detect(entries)
    assert [%{metadata: %{"hosts" => [@vm4, @vm7]}}] = ConnectionFailure.detect(entries)
  end

  test "end to end: the one-VM spike names server7 only, and the fleet map colours only server7" do
    [finding] = ErrorRateSpike.detect(lines(60, @vm7, "merge spill_full"))

    obs =
      Correlator.log_finding_observation(%{
        id: "spike",
        project_slug: "example_app",
        rule_name: :error_rate_spike,
        scope_key: "example_app",
        severity: finding.severity,
        message: finding.message,
        metadata: finding.metadata,
        detected_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now()
      })

    assert for("server:" <> s <- obs.entities, do: s) == ["server7"]

    graph =
      EntityGraph.build(for s <- ~w(server4 server5 server6 server7), do: {"example_app", s})

    [situation] = Correlator.correlate([obs], graph)
    situation = Map.put(situation, :band, "P2")

    fleet =
      FleetMap.assemble(%{
        graph: graph,
        servers: Enum.map(~w(server4 server5 server6 server7), &%{name: &1}),
        situations: [situation]
      })

    assert fleet |> Enum.filter(& &1.band) |> Enum.map(& &1.name) == ["server7"]
  end
end

defmodule OpsCenter.Insight.SecurityBurstTest do
  @moduledoc """
  B-2484 ground truth — the 11-07 storm as the golden replay, plus the
  synthetic unknown-key copy.

  The 11-07 16:49Z storm: about 28 Falco "Read sensitive file untrusted"
  events over 4 hosts — a visudo run (exempted by B-2615 since). The operator
  had accessed the host from a KNOWN key shortly before, and an Ansible run
  was in progress: the benign_change hint. Golden expectations:

    * the 28 events correlate into ONE situation (keyed on the falco rule);
    * the benign burst is DISCOUNTED — below P2;
    * the same burst with an UNKNOWN key reaches P1/P2 (the scorer's
      exploitation_evidence factor, no discount).
  """

  use ExUnit.Case, async: true

  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Scorer

  @rule "Read sensitive file untrusted"
  @hosts ~w(server4 server5 server6 server7)
  @storm_start ~U[2026-11-07 16:49:00Z]

  defp storm_events(key_role) do
    # ~28 events over 4 hosts in ~4 minutes, 7 per host.
    for {host, i} <- Enum.with_index(@hosts),
        j <- 0..6 do
      at = DateTime.shift(@storm_start, second: i * 30 + j * 5)

      then(
        %{
          kind: :security,
          source_ref: "security:falco:#{host}:#{i}#{j}#{key_role}",
          entities: ["server:#{host}", "falco:#{@rule}", "exepath:/usr/sbin/visudo"],
          facts: %{
            "source" => "falco",
            "rule" => @rule,
            "severity" => "warning",
            "message" => "Read sensitive file untrusted",
            "exepath" => "/usr/sbin/visudo"
          },
          observed_at: at
        },
        fn s ->
          if key_role == :unknown,
            do: s,
            else: Map.put(s, :metadata, %{"benign_change" => true})
        end
      )
    end
  end

  defp correlate(signals, now) do
    observations = Enum.map(signals, &Correlator.security_observation/1)
    by_ref = Map.new(observations, fn o -> {o.ref, o} end)

    situations =
      observations
      |> Correlator.correlate(EntityGraph.empty(), [])
      |> Enum.map(fn s ->
        members = Enum.map(s.members, &Map.fetch!(by_ref, &1))
        s = Map.put(s, :ownership, "unowned")
        Map.merge(s, Scorer.score(s, members, now))
      end)

    {observations, situations}
  end

  describe "the golden replay (benign operator run)" do
    test "28 events over 4 hosts are ONE situation" do
      {_, situations} = correlate(storm_events(:benign), @storm_start)

      assert [burst] = Enum.filter(situations, &(&1.rule == "security_burst"))
      assert length(burst.members) == 28
      # Keyed on the RULE — stable across ticks and hosts.
      assert burst.key == "security_burst:falco:#{@rule}"
      assert burst.root_entities == ["falco:#{@rule}"]
    end

    test "the benign burst is discounted: not P1, not P2" do
      {_, situations} = correlate(storm_events(:benign), @storm_start)

      assert [burst] = Enum.filter(situations, &(&1.rule == "security_burst"))
      assert burst.band in ["P3", "P4"], "benign storm scored #{burst.score} (#{burst.band})"

      assert Enum.any?(
               burst.factors,
               &(&1["name"] == "exploitation_evidence" and &1["value"] == 0.0)
             )

      assert Enum.any?(
               burst.factors,
               &(&1["name"] == "ownership" and &1["benign_change"] == true)
             )
    end
  end

  describe "the synthetic copy (unknown key, no operator context)" do
    test "the same burst reaches P1/P2 and carries exploitation evidence" do
      {_, situations} = correlate(storm_events(:unknown), @storm_start)

      assert [burst] = Enum.filter(situations, &(&1.rule == "security_burst"))
      assert burst.band in ["P1", "P2"], "unknown storm scored #{burst.score} (#{burst.band})"

      assert Enum.any?(
               burst.factors,
               &(&1["name"] == "exploitation_evidence" and &1["value"] == 1.0)
             )

      refute Enum.any?(
               burst.factors,
               &(&1["name"] == "ownership" and &1["benign_change"] == true)
             )
    end
  end

  test "a single security event is evidence, never a situation" do
    {observations, situations} =
      correlate(
        [
          %{
            kind: :security,
            source_ref: "security:falco:server5:one-off",
            entities: ["server:server5", "falco:#{@rule}"],
            facts: %{"source" => "falco", "rule" => @rule, "severity" => "info", "message" => "x"},
            observed_at: @storm_start,
            metadata: %{}
          }
        ],
        @storm_start
      )

    assert length(observations) == 1
    assert situations == []
  end

  test "two bursts of DIFFERENT rules are different situations" do
    events = storm_events(:benign)

    other =
      events
      |> Enum.take(2)
      |> Enum.map(fn e ->
        e
        |> Map.put(:entities, ["server:server4", "falco:Other rule"])
        |> Map.update!(:facts, &Map.put(&1, "rule", "Other rule"))
        |> Map.update!(:source_ref, &("other" <> &1))
      end)

    {_, situations} = correlate(events ++ other, @storm_start)

    keys = Enum.map(situations, & &1.key)
    assert "security_burst:falco:#{@rule}" in keys
    assert "security_burst:falco:Other rule" in keys
  end
end

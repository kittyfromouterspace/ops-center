defmodule OpsCenter.Insight.ScorerTest do
  @moduledoc """
  B-2481: the scorer ranks what matters above what is merely numerous.

  Fixture: the frozen prod board of 2026-11-04, run through the real
  correlator. The acceptance bar from the ticket: the Ash multitenancy CVE
  (EEF-CVE-2026-96581, blog) and the 118x error-rate spike on
  third_app rank ABOVE the Bandit memory CVEs — even though the
  Bandit advisory spans three projects and the spike is filed at `info`.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Scorer

  @board "test/support/fixtures/insight/board_2026_11_04.json"
         |> File.read!()
         |> Jason.decode!()
         |> Map.fetch!("alerts")

  setup_all do
    observations = Enum.map(@board, &Correlator.observation/1)
    by_ref = Map.new(observations, &{&1.ref, &1})

    scored =
      observations
      |> Correlator.correlate(EntityGraph.empty())
      |> Enum.map(&Map.merge(&1, Scorer.score(&1, Enum.map(&1.members, fn ref -> by_ref[ref] end))))

    %{scored: scored}
  end

  defp by_key(scored, key), do: Enum.find(scored, &(&1.key == key)) || flunk("no situation #{key}")

  defp spike(scored) do
    id = Enum.find(@board, &(&1["alert_type"] == "error_rate_spike"))["id"]
    Enum.find(scored, &("alerts:#{id}" in &1.members))
  end

  describe "golden: the 2026-11-04 board" do
    test "the tenancy-break CVE and the 118x spike outrank every Bandit memory CVE", %{
      scored: scored
    } do
      ash = Enum.find(scored, &("advisory:EEF-CVE-2026-96581" in &1.entities))
      spike = spike(scored)

      bandit =
        Enum.filter(scored, fn s ->
          Enum.any?(s.entities, &String.starts_with?(&1, "package:bandit@"))
        end)

      # Both Bandit advisories on the board: the 3-project one and other_app's.
      assert length(bandit) == 2

      for b <- bandit do
        assert ash.score > b.score, "ash #{ash.score} <= bandit #{b.key} #{b.score}"
        assert spike.score > b.score, "spike #{spike.score} <= bandit #{b.key} #{b.score}"
      end
    end

    test "the factors explain why", %{scored: scored} do
      ash = Enum.find(scored, &("advisory:EEF-CVE-2026-96581" in &1.entities))
      bandit = by_key(scored, "same_advisory:advisory:EEF-CVE-2026-111101")
      spike = spike(scored)

      assert factor(ash, "security_class") == 1.0
      assert factor(bandit, "security_class") == 0.5
      assert factor(bandit, "blast_radius") == 0.6
      # log10(118) / 2, read from the rule's message ("118.0x baseline").
      assert_in_delta factor(spike, "anomaly_magnitude"), 1.0, 0.001
    end

    test "a critical single-project outage outranks every situation on the board, at P1" do
      outage =
        Correlator.observation(%{
          id: "site-down",
          alert_type: "http_down",
          service_name: "blog",
          severity: "critical",
          category: "availability",
          message: "blog is not answering",
          owner_slug: "blog",
          metadata: %{}
        })

      observations = [outage | Enum.map(@board, &Correlator.observation/1)]
      by_ref = Map.new(observations, &{&1.ref, &1})

      [top | rest] =
        observations
        |> Correlator.correlate(EntityGraph.empty())
        |> Enum.map(&Map.merge(&1, Scorer.score(&1, Enum.map(&1.members, fn ref -> by_ref[ref] end))))
        |> Enum.sort_by(& &1.score, :desc)

      assert top.members == ["alerts:site-down"]
      assert top.band == "P1"
      assert Enum.all?(rest, &(&1.score < top.score))
    end

    test "an unattributed critical availability alert is not an outage (an off-mesh project node)",
         %{
           scored: scored
         } do
      scraper = Enum.find(@board, &(&1["alert_type"] == "project_node_stuck"))
      s = Enum.find(scored, &("alerts:#{scraper["id"]}" in &1.members))

      assert factor(s, "outage") == 0.0
      refute s.band == "P1"
    end

    test "every score is reproducible from its stored factors and version", %{scored: scored} do
      total = Scorer.weights() |> Map.values() |> Enum.sum()

      for s <- scored do
        assert s.scorer_version == Scorer.version()
        raw = s.factors |> Enum.map(& &1["contribution"]) |> Enum.sum()
        floor = s.factors |> Enum.map(&Map.get(&1, "floor", 0)) |> Enum.max()
        mult = Enum.find(s.factors, &(&1["name"] == "ownership"))["multiplier"]
        assert s.score == max(round(raw / total * 100 * mult), floor), s.key
        assert s.band == Scorer.band(s.score)
      end
    end
  end

  defp factor(s, name), do: Enum.find(s.factors, &(&1["name"] == name))["value"]

  describe "factors (pure)" do
    test "security_class reads what the advisory lets an attacker do" do
      assert Scorer.security_class("one tenant can read, overwrite and take over another tenant's records") == 1.0

      assert Scorer.security_class("log_out_everywhere leaves sessions valid after a password reset") == 1.0

      assert Scorer.security_class("1-byte chunks amplify memory use in Bandit") == 0.5
      assert Scorer.security_class("a header is parsed leniently") == 0.25
    end

    test "a non-advisory alert carries no security class" do
      assert Scorer.security_class([%{metadata: %{}, message: "take over the session"}]) == 0.0
    end

    test "anomaly magnitude: facts first, else the message; 10x = 0.5, flat = 0" do
      assert_in_delta Scorer.anomaly_magnitude([%{metadata: %{"ratio" => 10}, message: ""}]),
                      0.5,
                      0.001

      assert_in_delta Scorer.anomaly_magnitude([
                        %{metadata: %{}, message: "spiked to 4/min (10.0x baseline of 0.4/min)"}
                      ]),
                      0.5,
                      0.001

      assert Scorer.anomaly_magnitude([%{metadata: %{"ratio" => 0.5}, message: ""}]) == 0.0
      assert Scorer.anomaly_magnitude([%{metadata: %{}, message: "nothing numeric"}]) == 0.0
    end

    test "bands" do
      assert Scorer.band(80) == "P1"
      assert Scorer.band(55) == "P1"
      assert Scorer.band(40) == "P2"
      assert Scorer.band(28) == "P2"
      assert Scorer.band(20) == "P3"
      assert Scorer.band(5) == "P4"
    end
  end

  describe "B-3227: persistence for single situations" do
    test "a single alert open 7 days has persistence 1.0 (full at 72h)" do
      p = Scorer.persistence(%{first_seen_at: ~U[2026-11-08 04:00:00Z]}, ~U[2026-11-15 04:00:00Z])

      assert p.value == 1.0
      assert p.hours == 168
      refute p.all_replicas
    end

    test "a day-old single is a third of the way up the ramp" do
      p = Scorer.persistence(%{first_seen_at: ~U[2026-11-14 04:00:00Z]}, ~U[2026-11-15 04:00:00Z])

      assert_in_delta p.value, 24 / 72, 0.001
      assert p.hours == 24
    end

    test "first_seen_at may arrive as an ISO string" do
      p = Scorer.persistence(%{first_seen_at: "2026-11-15T04:00:00Z"}, ~U[2026-11-15 04:00:00Z])

      assert p.value == 0.0
      assert p.hours == 0
    end

    test "no timestamp at all scores 0 (and claims no floor)" do
      assert Scorer.persistence(%{first_seen_at: nil}, ~U[2026-11-15 04:00:00Z]) == %{
               value: 0.0,
               hours: nil,
               all_replicas: false
             }
    end

    test "whole-hour rounding kept — 3h59m scores like 3h (CorrelateJob no-op skip)" do
      situation = %{first_seen_at: ~U[2026-11-15 00:00:00Z]}

      assert Scorer.persistence(situation, ~U[2026-11-15 03:59:00Z]).value ==
               Scorer.persistence(situation, ~U[2026-11-15 03:00:00Z]).value
    end

    test "shared_symptom path unchanged: 6h edge is full and all_replicas flags the floor" do
      situation = %{
        first_seen_at: ~U[2026-11-15 00:00:00Z],
        evidence: [
          %{
            rule: "shared_symptom",
            numbers: %{"first_seen" => "2026-11-15T00:00:00Z", "all_replicas" => true}
          }
        ]
      }

      p = Scorer.persistence(situation, ~U[2026-11-15 06:00:00Z])

      assert p.value == 1.0
      assert p.hours == 6
      assert p.all_replicas
    end

    test "shared_symptom beats the single fallback: the edge's clock wins" do
      # Edge says first_seen 22:00 (6h ago); the situation's own first_seen_at
      # is newer (4h). Shared-class continuity must drive, not the alert age.
      situation = %{
        first_seen_at: ~U[2026-11-15 00:00:00Z],
        evidence: [
          %{rule: "shared_symptom", numbers: %{"first_seen" => "2026-11-14T22:00:00Z"}}
        ]
      }

      p = Scorer.persistence(situation, ~U[2026-11-15 04:00:00Z])

      assert p.hours == 6
      assert_in_delta p.value, 1.0, 0.001
      refute p.all_replicas
    end
  end

  describe "B-3226: graded exploitation_evidence for edge scans" do
    defp scan_signal(ip, evidence, suffix) do
      %{
        kind: :security,
        source_ref: "security:edge_scan:#{ip}:#{suffix}",
        entities: ["source_ip:#{ip}", "edge:scan", "project:blog"],
        facts: %{
          "source" => "edge",
          "rule" => "edge_scan",
          "severity" => "warning",
          "message" => "21 4xx from #{ip}",
          "source_ip" => ip,
          "standalone" => true,
          "sensitive_hits" => if(evidence == 1.0, do: 1, else: 0),
          "exploitation_evidence" => evidence
        },
        observed_at: ~U[2026-11-15 04:00:00Z],
        metadata: %{}
      }
    end

    defp scored(observations, at) do
      by_ref = Map.new(observations, &{&1.ref, &1})

      observations
      |> Correlator.correlate(EntityGraph.empty())
      |> Enum.map(fn s ->
        Map.merge(s, Scorer.score(s, Enum.map(s.members, &Map.fetch!(by_ref, &1)), at))
      end)
    end

    test "a pure 404/403 spray scores the probe grade: factor 0.0" do
      ip = "203.0.113.41"

      observations =
        Enum.map(
          [scan_signal(ip, 0.0, "a"), scan_signal(ip, 0.0, "b")],
          &Correlator.security_observation/1
        )

      [burst] =
        Enum.filter(
          scored(observations, ~U[2026-11-15 04:07:00Z]),
          &(&1.rule == "edge_scan_burst")
        )

      f = Enum.find(burst.factors, &(&1["name"] == "exploitation_evidence"))
      assert f["value"] == 0.0
    end

    test "evidence that landed (fact 1.0) drives the factor to 1.0" do
      ip = "203.0.113.42"

      observations =
        Enum.map(
          [scan_signal(ip, 1.0, "a"), scan_signal(ip, 1.0, "b")],
          &Correlator.security_observation/1
        )

      [burst] =
        Enum.filter(
          scored(observations, ~U[2026-11-15 04:07:00Z]),
          &(&1.rule == "edge_scan_burst")
        )

      f = Enum.find(burst.factors, &(&1["name"] == "exploitation_evidence"))
      assert f["value"] == 1.0
    end

    test "a pure 404/403 spray scores P4 — a crawler, not an intrusion — and the title names its target" do
      ip = "203.0.113.44"

      observations =
        Enum.map(
          [scan_signal(ip, 0.0, "a"), scan_signal(ip, 0.0, "b")],
          &Correlator.security_observation/1
        )

      [burst] =
        Enum.filter(
          scored(observations, ~U[2026-11-15 04:07:00Z]),
          &(&1.rule == "edge_scan_burst")
        )

      assert burst.band == "P4"
      # the `project:blog` entity lifts into the situation: blast radius and a
      # title that names the target instead of "on unknown"/"related alerts".
      assert burst.projects == ["blog"]
      assert burst.blast_radius == 1
      assert burst.title =~ "blog"
    end

    test "a scan that landed 2xx on a sensitive path stays P2+" do
      ip = "203.0.113.45"

      observations =
        Enum.map(
          [scan_signal(ip, 1.0, "a"), scan_signal(ip, 1.0, "b")],
          &Correlator.security_observation/1
        )

      [burst] =
        Enum.filter(
          scored(observations, ~U[2026-11-15 04:07:00Z]),
          &(&1.rule == "edge_scan_burst")
        )

      assert burst.score >= 28
      assert burst.band in ["P1", "P2"]
    end

    test "the grade is the MAX across security members — a member WITHOUT the fact (sshd) keeps 1.0" do
      ip = "203.0.113.43"

      sshd = %{
        kind: :security,
        source_ref: "security:sshd:server5:#{ip}:1",
        entities: ["server:server5", "source_ip:#{ip}"],
        facts: %{
          "source" => "sshd",
          "rule" => "ssh_auth_failure_burst",
          "severity" => "warning",
          "message" => "12 auth failures from #{ip}",
          "source_ip" => ip
        },
        observed_at: ~U[2026-11-15 04:05:00Z],
        metadata: %{}
      }

      observations =
        Enum.map(
          [scan_signal(ip, 0.0, "a"), scan_signal(ip, 0.0, "b"), sshd],
          &Correlator.security_observation/1
        )

      # The rescans label the component edge_scan_burst (root precedence), but
      # all three members share one IP — one situation, factor graded across
      # members: the sshd member has NO evidence fact, so it keeps 1.0.
      [cross] =
        Enum.filter(scored(observations, ~U[2026-11-15 04:07:00Z]), fn s ->
          sshd.source_ref in s.members
        end)

      assert length(cross.members) == 3

      f = Enum.find(cross.factors, &(&1["name"] == "exploitation_evidence"))
      assert f["value"] == 1.0
    end
  end
end

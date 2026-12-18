defmodule OpsCenter.Monitoring.Rules.MeilisearchIndexingStalledTest do
  @moduledoc """
  B-783 + B-3418. A stall is the SAME batch with the SAME progress counters
  across two observations — not a batch that merely got old.

  2026-12-04: uid `700233` (60.45M `marks_gold_cn` docs) was advancing at
  560-750k docs/min on 7-8 cores, yet crossed the 15/30 min age thresholds on
  all three hosts and nearly triggered a `stop_start` that would have thrown
  away an hour of indexing. These tests pin the difference.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.MeilisearchIndexingStalled, as: Rule

  defp task(started_at), do: %{"startedAt" => started_at}

  defp iso(now, seconds_ago), do: now |> DateTime.shift(second: -seconds_ago) |> DateTime.to_iso8601()

  # The real /batches progress shape: a documentAdditionOrUpdate step whose
  # `finished` advances while the batch is healthy.
  defp batch(finished, opts \\ []) do
    %{
      "uid" => Keyword.get(opts, :uid, 700_233),
      "startedAt" => Keyword.get(opts, :started_at, iso(DateTime.utc_now(), 2_400)),
      "details" => %{"receivedDocuments" => 60_451_021},
      "progress" => %{
        "percentage" => finished / 60_451_021 * 100,
        "steps" => [
          %{
            "current" => "indexing documents",
            "finished" => finished,
            "total" => 60_451_021,
            "per_document" => true
          }
        ]
      }
    }
  end

  defp observation(finished, at, opts \\ []) do
    Rule.observation_from_batch(Map.put(batch(finished, opts), "server", "server7"), at)
  end

  defp advance(previous, finished, seconds_later, opts \\ []) do
    now = previous.observed_at + seconds_later
    current = observation(finished, now, opts)
    rate = (finished - previous.finished) / seconds_later
    {previous, Map.put(current, :last_rate, rate)}
  end

  describe "age_from/2 (legacy /tasks fallback)" do
    test "reports the age of the OLDEST in-flight batch" do
      now = DateTime.utc_now()
      results = [task(iso(now, 60)), task(iso(now, 900)), task(iso(now, 120))]

      assert {:ok, age} = Rule.age_from(results, now)
      assert age >= 899 and age <= 901
    end

    test "a batch shares one startedAt across its tasks — any of them identifies it" do
      now = DateTime.utc_now()
      ts = iso(now, 780)

      assert {:ok, age} = Rule.age_from([task(ts), task(ts), task(ts)], now)
      assert age >= 779 and age <= 781
    end

    test "malformed or missing startedAt yields :unknown, not a bogus age" do
      now = DateTime.utc_now()
      assert Rule.age_from([%{"uid" => 1}], now) == :unknown
      assert Rule.age_from([task("not-a-timestamp")], now) == :unknown
      assert Rule.age_from([], now) == :unknown
    end

    test "a clock skew that would yield a negative age is clamped to 0" do
      now = DateTime.utc_now()
      future = now |> DateTime.shift(minute: 2) |> DateTime.to_iso8601()

      assert {:ok, 0} = Rule.age_from([task(future)], now)
    end
  end

  describe "fingerprint/1" do
    test "advancing counters produce a different fingerprint" do
      assert Rule.fingerprint(batch(14_690_000)["progress"]) !=
               Rule.fingerprint(batch(15_260_000)["progress"])
    end

    test "identical counters produce an identical fingerprint" do
      assert Rule.fingerprint(batch(15_260_000)["progress"]) ==
               Rule.fingerprint(batch(15_260_000)["progress"])
    end

    test "a progress map with no counters has no fingerprint" do
      assert Rule.fingerprint(%{}) == nil
      assert Rule.fingerprint(%{"steps" => []}) == nil
      assert Rule.fingerprint(%{"current" => "indexing"}) == nil
    end
  end

  describe "observation_from_batch/2" do
    test "extracts uid, progress, percentage and document counts" do
      now = System.system_time(:second)
      obs = Rule.observation_from_batch(Map.put(batch(15_260_000), "server", "server7"), now)

      assert obs.server == "server7"
      assert obs.batch_uid == 700_233
      assert obs.finished == 15_260_000
      assert obs.total == 60_451_021
      assert obs.percentage > 25.0 and obs.percentage < 26.0
      assert obs.observed_at == now
      assert obs.fingerprint
    end
  end

  describe "decision/2 — progress, not age" do
    test "a large batch advancing at ~10k docs/s NEVER fires, however old" do
      # The 2026-12-04 shape: same uid for hours, but counters move every tick.
      now = System.system_time(:second)
      first = observation(14_690_000, now - 3_600)
      {previous, current} = advance(first, 15_260_000, 60)

      assert Rule.decision(previous, current) == nil

      # And after 40 more minutes of steady progress (age now > 30 min):
      later = observation(30_000_000, now + 2_400)
      assert Rule.decision(current, later) == nil
    end

    test "frozen progress for > 15m fires a warning" do
      first = observation(15_260_000, 1_000_000)
      {previous, current} = advance(first, 15_260_000, 16 * 60)

      f = Rule.decision(previous, current)
      assert f.severity == :warning
      assert f.scope_key == "server7"
      assert f.metadata["detection"] == "progress"
      assert f.metadata["batch_uid"] == 700_233
      assert f.metadata["stalled_for_seconds"] == 16 * 60
    end

    test "frozen progress for > 30m escalates to critical" do
      first = observation(15_260_000, 1_000_000)
      {previous, current} = advance(first, 15_260_000, 31 * 60)

      assert Rule.decision(previous, current).severity == :critical
    end

    test "frozen progress below the threshold stays quiet" do
      first = observation(15_260_000, 1_000_000)
      {previous, current} = advance(first, 15_260_000, 14 * 60)

      assert Rule.decision(previous, current) == nil
    end

    test "a uid change between ticks resets the clock" do
      first = observation(15_260_000, 1_000_000, uid: 700_233)
      # A brand new batch with identical counters is NOT the same freeze.
      current = observation(15_260_000, 1_000_000 + 40 * 60, uid: 700_999)

      assert Rule.decision(first, current) == nil
    end

    test "an advancing fingerprint resets the clock even if age keeps growing" do
      first = observation(15_260_000, 1_000_000)
      {_, moved} = advance(first, 15_260_000 + 1, 20 * 60)

      assert Rule.decision(first, moved) == nil
    end

    test "the finding carries the observed rate and an ETA" do
      # 570k docs in 60 s = 9.5k docs/s = ~570k docs/min.
      first = observation(14_690_000, 1_000_000)
      # The store keeps the ADVANCING observation (with its rate sample) as the
      # baseline; the next tick finds it frozen.
      {_before, advancing} = advance(first, 15_260_000, 60)
      frozen = Map.put(advancing, :observed_at, advancing.observed_at + 16 * 60)

      f = Rule.decision(advancing, frozen)
      assert f.message =~ "570k docs/min"
      assert f.message =~ "min left"
      assert f.metadata["last_observed_docs_per_min"] == 570_000
    end

    test "the first observation of a batch cannot fire" do
      assert Rule.decision(nil, observation(15_260_000, 1_000_000)) == nil
    end
  end

  describe "decision/2 — age fallback" do
    defp fallback_observation(age_s) do
      now = 2_000_000

      %{
        server: "server5",
        batch_uid: nil,
        fingerprint: nil,
        percentage: nil,
        finished: nil,
        total: nil,
        age_s: age_s,
        observed_at: now,
        last_rate: nil
      }
    end

    test "no progress counters + old batch warns, but is never critical" do
      previous = fallback_observation(16 * 60)
      current = fallback_observation(31 * 60)

      f = Rule.decision(previous, current)
      assert f.severity == :warning
      assert f.metadata["detection"] == "age"
    end

    test "no counters + a young batch stays quiet" do
      assert Rule.decision(fallback_observation(700), fallback_observation(800)) == nil
    end
  end

  describe "the remediation hint carries the new trap" do
    test "requires confirming frozen progress before stop/start" do
      hint = Rule.remediation_hint()

      assert hint =~ "FROZEN"
      assert hint =~ "progress"
      assert hint =~ "stop" and hint =~ "start"
      assert Rule.remediation().note =~ "progress is confirmed frozen"
    end
  end
end

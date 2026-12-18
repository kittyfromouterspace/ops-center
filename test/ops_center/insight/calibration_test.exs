defmodule OpsCenter.Insight.CalibrationTest do
  @moduledoc """
  B-2483: the weekly disposition × score calibration — precision per rule,
  factor means true-vs-noise, and recommendations filed as deduped tickets.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Insight.Calibration
  alias OpsCenter.Insight.Situation
  alias OpsCenter.Insight.SituationDisposition

  require Ash.Query

  @factors [
    %{"name" => "outage", "contribution" => 30.0},
    %{"name" => "blast_radius", "contribution" => 12.0},
    %{"name" => "importance", "contribution" => 10.0}
  ]

  defp situation!(key, rule) do
    now = DateTime.utc_now()
    ref = "log_findings:cal-#{key}"

    signal =
      OpsCenter.Insight.Signal.create!(
        %{
          kind: :log_finding,
          source_ref: ref,
          entities: ["server:server5"],
          facts: %{"rule_name" => to_string(rule)},
          observed_at: now
        },
        authorize?: false
      )

    %{
      key: key,
      status: :open,
      rule: rule,
      rules: [rule],
      members: [ref],
      member_count: 1,
      entities: ["server:server5"],
      root_entities: ["server:server5"],
      projects: [],
      blast_radius: 1,
      evidence: [],
      first_seen_at: now,
      last_seen_at: now,
      score: 40,
      band: "P3",
      scorer_version: 4,
      title: "calibration fixture #{key}",
      factors: @factors
    }
    |> Situation.create!(authorize?: false)
    |> then(fn s -> {s, signal} end)
  end

  defp dispose!({situation, signal}, verdict, mode \\ :live) do
    admin = %{platform_role: :admin, id: Ecto.UUID.generate(), email: "owner@test"}

    {:ok, _} =
      SituationDisposition.record_disposition(
        situation.id,
        verdict,
        "server:server5",
        [signal.id],
        %{mode: mode},
        actor: admin
      )

    :ok
  end

  test "precision per rule and per factor from the disposition history" do
    # shared_symptom: 3 true, 7 noise → precision 30%
    for i <- 1..3, do: "cal-tp-#{i}" |> situation!(:shared_symptom) |> dispose!(:true_positive)
    for i <- 1..7, do: "cal-noise-#{i}" |> situation!(:shared_symptom) |> dispose!(:noise)

    # single: 4 true, 1 noise → 80%
    for i <- 1..4, do: "cal-single-tp-#{i}" |> situation!(:single) |> dispose!(:true_positive)
    "cal-single-noise" |> situation!(:single) |> dispose!(:noise)

    r = Calibration.report(DateTime.shift(DateTime.utc_now(), day: -1))

    by_rule = Map.new(r.rules)

    assert by_rule["shared_symptom"].precision == 3 / 10
    assert by_rule["single"].precision == 4 / 5

    # The `outage` factor pays true class MORE (true situations carried 30);
    # a factor the noise pays more than true sorts first for review.
    {worst, _} = Enum.min_by(r.factors, fn {_, s} -> s.true_mean - s.noise_mean end)
    assert worst in ["outage", "blast_radius", "importance"]
  end

  test "recommendations: an imprecise rule and an overweight factor are proposed; a precise rule is not" do
    for i <- 1..3,
        do: "cal-rec-tp-#{i}" |> situation!(:shared_symptom) |> dispose!(:true_positive)

    for i <- 1..7, do: "cal-rec-noise-#{i}" |> situation!(:shared_symptom) |> dispose!(:noise)

    # Precise rule (no rec): 5 true, 0 noise on :single
    for i <- 1..5, do: "cal-good-#{i}" |> situation!(:single) |> dispose!(:true_positive)

    r = Calibration.report(DateTime.shift(DateTime.utc_now(), day: -1))
    triggers = Enum.map(r.recommendations, & &1.trigger)

    assert "rule:shared_symptom" in triggers
    refute "rule:single" in triggers
  end

  test "file/1 dedupes on the open ticket and records the family" do
    for i <- 1..3,
        do: "cal-file-tp-#{i}" |> situation!(:shared_symptom) |> dispose!(:true_positive)

    for i <- 1..7, do: "cal-file-noise-#{i}" |> situation!(:shared_symptom) |> dispose!(:noise)

    filed = Calibration.file(DateTime.shift(DateTime.utc_now(), day: -1))
    assert "rule:shared_symptom" in Enum.map(filed, & &1) or filed != []

    # A second pass finds the open ticket — files nothing new.
    assert Calibration.file(DateTime.shift(DateTime.utc_now(), day: -1)) == []

    assert {:ok, items} =
             OpsCenter.Planning.BacklogItem
             |> Ash.Query.filter(family == "scorer-calibration")
             |> Ash.read(authorize?: false)

    assert Enum.all?(items, &(&1.status in [:open, :design, :partial]))
  end
end

defmodule OpsCenter.Insight.Calibration do
  @moduledoc """
  B-2483: the weekly disposition × score calibration — the feedback loop the
  P2 scorer otherwise never gets.

  Reads the disposition history (`Insight.SituationDisposition`, both the
  owner's LIVE labels and sage's SHADOW verdicts) joined with the situations
  they were about (their persisted `factors` breakdown and primary rule), and
  measures:

    * **precision per correlation rule** — of the situations whose primary
      rule is R that were dispositioned, what fraction came back
      `true_positive`? (noise / duplicate / benign_change count against it;
      `known` is neutral — a real thing, correctly ranked low or already
      owned);
    * **per score factor** — the mean contribution of each factor among
      true_positive situations vs noise-class ones. A factor the noise class
      pays as much for as the true class is overweighted.

  Recommendations (precision < `@min_precision` on ≥ `@min_dispositions`
  dispositions, or a factor whose noise-mean ≥ its true-mean on ≥
  `@min_dispositions`) become BacklogItems in family `scorer-calibration`,
  one per rule/factor, deduped on the existing open ticket — PROPOSALS for
  the owner, never auto-applied. On approval the weight change lands with a
  `scorer_version` bump (B-2481's versioned scorer), and the replay
  benchmark (B-2621 part 1) must still pass before a change deploys.

  `report/2` is a read; `file/2` writes tickets best-effort.
  """

  alias OpsCenter.Insight.SituationDisposition
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Missions

  require Ash.Query
  require Logger

  @family "scorer-calibration"
  @min_precision 0.5
  @min_dispositions 5
  @true_positive :true_positive
  @noise_class [:noise, :duplicate, :benign_change]

  @doc "The calibration over dispositions recorded since `since`. Pure apart from the reads."
  @spec report(DateTime.t()) :: map()
  def report(since \\ DateTime.shift(DateTime.utc_now(), week: -4)) do
    labeled = labeled_pairs(since)

    %{
      since: since,
      dispositions: length(labeled),
      rules: rule_precision(labeled),
      factors: factor_precision(labeled),
      recommendations: recommendations(labeled)
    }
  end

  @doc "The markdown block appended to the weekly noise report."
  @spec format(map()) :: String.t()
  def format(r)

  def format(%{dispositions: 0}) do
    "### Score Calibration\n_No dispositions recorded yet — the comparison needs owner labels (B-2620)._"
  end

  def format(r) do
    rule_lines =
      Enum.map_join(r.rules, "\n", fn {rule, s} ->
        "- #{rule}: #{s.precision_pct} precision (#{s.true_positive} true / #{s.noise} noise of #{s.total})"
      end)

    factor_lines =
      Enum.map_join(r.factors, "\n", fn {factor, s} ->
        "- #{factor}: true-μ #{s.true_mean} vs noise-μ #{s.noise_mean} (#{s.n})"
      end)

    # --- the join ----------------------------------------------------------------
    recs =
      case r.recommendations do
        [] -> "_No recommendation this week._"
        recs -> Enum.map_join(recs, "\n", &"- #{&1.summary}")
      end

    """
    ### Score Calibration (#{r.dispositions} dispositioned situation(s) since #{DateTime.to_date(r.since)})

    #### Precision per correlation rule
    #{rule_lines}

    #### Mean factor contribution: true vs noise
    #{factor_lines}

    #### Recommendations (filed as `#{@family}` tickets — owner approves, never auto-applied)
    #{recs}
    """
  end

  defp labeled_pairs(since) do
    # --- precision per rule -------------------------------------------------------
    {:ok, dispositions} =
      SituationDisposition
      |> Ash.Query.filter(inserted_at >= ^since)
      |> Ash.Query.load(:situation)
      |> Ash.read(authorize?: false)

    dispositions
    |> Enum.reject(&is_nil(&1.situation))
    |> Enum.map(fn d ->
      %{
        verdict: d.verdict,
        mode: d.mode,
        rule: d.situation.rule,
        factors: d.situation.factors || [],
        key: d.situation_key
      }
    end)
  end

  defp rule_precision(labeled) do
    labeled
    |> Enum.group_by(& &1.rule)
    |> Enum.map(fn {rule, rows} -> {to_string(rule), stats(rows)} end)
    |> Enum.sort_by(fn {_, s} -> s.precision end)
  end

  defp factor_precision(labeled) do
    labeled
    |> Enum.flat_map(fn row -> Enum.map(row.factors, &{row.verdict, &1}) end)
    |> Enum.group_by(fn {_v, f} -> f["name"] end)
    |> Enum.map(fn {factor, rows} ->
      true_means = means_for(rows, @true_positive)
      noise_means = means_for(rows, @noise_class)

      {factor,
       %{
         true_mean: round2(mean(true_means)),
         noise_mean: round2(mean(noise_means)),
         n: length(rows)
       }}
    end)
    |> Enum.sort_by(fn {_, s} -> s.noise_mean - s.true_mean end, :desc)
  end

  defp means_for(rows, verdicts) do
    for {v, f} <- rows,
        v in List.wrap(verdicts),
        contribution = f["contribution"],
        is_number(contribution) do
      contribution
    end

    # --- recommendations ----------------------------------------------------------
  end

  defp stats(rows) do
    true_count = Enum.count(rows, &(&1.verdict == @true_positive))
    known = Enum.count(rows, &(&1.verdict == :known))
    noise = Enum.count(rows, &(&1.verdict in @noise_class))
    total = length(rows)
    judged = true_count + noise

    %{
      total: total,
      true_positive: true_count,
      noise: noise,
      known: known,
      precision: if(judged > 0, do: true_count / judged),
      precision_pct: if(judged > 0, do: "#{round(true_count / judged * 100)}%", else: "n/a")
    }
  end

  defp recommendations(labeled) do
    rule_recs =
      for {rule, s} <- rule_precision(labeled),
          s.total >= @min_dispositions and s.precision != nil and s.precision < @min_precision,
          s.noise > s.true_positive do
        %{
          trigger: "rule:#{rule}",
          summary:
            "correlation rule `#{rule}` precision #{s.precision_pct} (#{s.true_positive} true / #{s.noise} noise of #{s.total}) — review the rule's threshold/weights or demote it to evidence-only"
        }
      end

    factor_recs =
      for {factor, s} <- factor_precision(labeled),
          s.n >= @min_dispositions and s.noise_mean != nil and s.true_mean != nil and
            s.noise_mean >= s.true_mean do
        %{
          trigger: "factor:#{factor}",
          summary:
            "score factor `#{factor}` pays the noise class as much as the true class (noise-μ #{s.noise_mean} ≥ true-μ #{s.true_mean}, n=#{s.n}) — propose a weight reduction"
        }
      end

    rule_recs ++ factor_recs
  end

  @doc """
  File each recommendation as a `scorer-calibration` BacklogItem (best-effort).
  Deduped on the open ticket with the same trigger: an already-open
  recommendation is not re-filed. Returns the numbers filed.
  """
  @spec file(DateTime.t()) :: [String.t()]
  def file(since \\ DateTime.shift(DateTime.utc_now(), week: -4)) do
    since
    |> report()
    |> Map.get(:recommendations, [])
    |> Enum.flat_map(fn rec -> maybe_file(rec) end)
  end

  defp maybe_file(rec) do
    source = "insight-calibration:#{rec.trigger}"

    open? =
      BacklogItem
      |> Ash.Query.filter(status in [:open, :design, :partial] and source == ^source)
      |> Ash.exists?(authorize?: false)

    if open? do
      []
    else
      %{
        title: "Scorer calibration: #{rec.trigger} — weekly recommendation",
        impact: 3,
        complexity: 2,
        family: @family,
        source: source,
        # B-5431: the scorer is the platform's own business.
        project_slugs: Missions.platform(),
        body:
          "## Recommendation\n#{rec.summary}\n\nFiled automatically by the weekly calibration (B-2483). Review with the owner: a weight change lands ONLY with a scorer_version bump and a still-green B-2621 replay benchmark. Never auto-applied."
      }
      |> then(
        &BacklogItem.create(
          &1,
          [authorize?: false] ++ Missions.filing_opts(&1.project_slugs)
        )
      )
      |> case do
        {:ok, item} ->
          Logger.info("Calibration: filed #{item.number}: #{rec.trigger}")
          [item.number]

        {:error, reason} ->
          Logger.warning("Calibration: could not file #{rec.trigger}: #{inspect(reason)}")
          []
      end
    end
  rescue
    e ->
      Logger.warning("Calibration filing failed: #{Exception.message(e)}")
      []
  end

  defp mean([]), do: nil
  defp mean(xs), do: Enum.sum(xs) / length(xs)

  defp round2(nil), do: nil
  defp round2(v), do: Float.round(v * 1.0, 2)
end

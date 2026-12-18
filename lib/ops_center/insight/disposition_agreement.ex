defmodule OpsCenter.Insight.DispositionAgreement do
  @moduledoc """
  B-2620: how often sage's SHADOW verdicts agree with the owner's LIVE ones.

  The P3 plan (B-2482) gives sage authority only after a shadow comparison,
  and P4's calibration (B-2483) learns from the owner's labels. This is that
  comparison: for every situation that has BOTH a shadow and a live verdict in
  the window (default 14 days), the latest of each is compared.

    * `pairs` / `agree` / `rate`: the overall agreement;
    * `by_rule`: per correlator rule (single, host_fanout, db_shared…);
    * `by_verdict`: per OWNER verdict, with what sage said instead;
    * `disagreements`: each one with both verdicts and both notes;
    * `owner_labels` / `shadow_only`: how many situations the owner labelled,
      and how many sage labelled that the owner never saw.

  `report/1` reads; `compare/2` is pure.
  """

  alias OpsCenter.Insight.Situation
  alias OpsCenter.Insight.SituationDisposition

  require Ash.Query

  @default_days 14

  @doc "The agreement report over the last `days` (default 14)."
  @spec report(pos_integer()) :: map()
  def report(days \\ @default_days) do
    since = DateTime.shift(DateTime.utc_now(), day: -days)

    rows =
      SituationDisposition
      |> Ash.Query.filter(inserted_at >= ^since)
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.read!(authorize?: false)

    ids = rows |> Enum.map(& &1.situation_id) |> Enum.uniq()

    situations =
      if ids == [],
        do: [],
        else: Situation |> Ash.Query.filter(id in ^ids) |> Ash.read!(authorize?: false)

    rows |> compare(Map.new(situations, &{&1.id, &1})) |> Map.put(:days, days)
  end

  @doc """
  Compare (pure). `rows` are disposition rows NEWEST FIRST; `situations` maps
  a situation id to its row (for rule / title / key).
  """
  @spec compare([map()], %{optional(String.t()) => map()}) :: map()
  def compare(rows, situations) do
    latest =
      Enum.reduce(rows, %{}, fn r, acc ->
        Map.update(acc, r.situation_id, %{r.mode => r}, &Map.put_new(&1, r.mode, r))
      end)

    pairs =
      for {id, %{shadow: shadow, live: live}} <- latest do
        s = Map.get(situations, id, %{})

        %{
          situation_id: id,
          key: Map.get(s, :key) || shadow.situation_key,
          title: Map.get(s, :title),
          rule: Map.get(s, :rule) || "unknown",
          agree: shadow.verdict == live.verdict,
          shadow: verdict(shadow),
          live: verdict(live)
        }
      end

    %{
      pairs: length(pairs),
      agree: Enum.count(pairs, & &1.agree),
      rate: rate(pairs),
      by_rule: tally(pairs, & &1.rule),
      by_verdict:
        pairs
        |> Enum.group_by(&to_string(&1.live.verdict))
        |> Map.new(fn {v, ps} ->
          {v,
           %{
             pairs: length(ps),
             agree: Enum.count(ps, & &1.agree),
             sage_said: Enum.frequencies_by(ps, &to_string(&1.shadow.verdict))
           }}
        end),
      disagreements:
        pairs
        |> Enum.reject(& &1.agree)
        |> Enum.sort_by(&(&1.live.at || ~U[1970-01-01 00:00:00Z]), {:desc, DateTime}),
      owner_labels: Enum.count(latest, fn {_, m} -> Map.has_key?(m, :live) end),
      shadow_only:
        Enum.count(latest, fn {_, m} ->
          Map.has_key?(m, :shadow) and not Map.has_key?(m, :live)
        end)
    }
  end

  defp verdict(r), do: %{verdict: r.verdict, note: r.note, by: r.recorded_by, at: r.inserted_at}

  defp tally(pairs, key) do
    pairs
    |> Enum.group_by(key)
    |> Map.new(fn {k, ps} ->
      {k, %{pairs: length(ps), agree: Enum.count(ps, & &1.agree), rate: rate(ps)}}
    end)
  end

  defp rate([]), do: nil
  defp rate(ps), do: Float.round(Enum.count(ps, & &1.agree) / length(ps), 3)
end

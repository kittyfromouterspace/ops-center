defmodule OpsCenter.Insight.Replay do
  @moduledoc """
  B-2621 (finishing B-2481's deferred eval): replay the correlator and scorer
  over history, and report where each known incident landed.

  ## How it rebuilds the past

  At each step `t` (default every 5 min) it rebuilds the open board as it was
  and runs it through the SAME code as `CorrelateJob`: `Correlator.correlate/3`
  then `Scorer.score/4`.

    * **Alerts:** episodes from the signal store. Each `alert_fired` opens an
      episode and the next `alert_resolved` for the same alert closes it. The
      alert's message and metadata come from its `alerts` row (signals don't
      keep them), merged with what the signal's entities and facts say (server,
      databases, advisory ids, CVSS). An episode with no resolve signal ends at
      the row's `resolved_at` if the row has since resolved, else stays open.
    * **Log findings:** `log_findings` keeps one row per episode with full
      metadata. A finding is open from `detected_at` until `resolved_at` + 15
      min (or `updated_at` + 30 min while unresolved): CorrelateJob's own
      hysteresis.
    * **Changes:** `:change` signals from the 24 h before `t`.
    * **Topology:** today's `EntityGraph`. It changes rarely, but a replay
      across a host move would attribute to the new layout.

  Not replayed: ownership (claim and proposal history aren't kept), so every
  situation scores as `unowned`, i.e. without the acked/in_flight discounts.
  This makes the replay pessimistic about noise.

  ## The evaluation rule (keep it for every scorer change)

  An incident is judged ONLY on the steps inside its window where a situation
  carried one of its match sets. A band a long-lived situation reached on
  another night, or before the incident started, is never credited to it.
  The first B-2624 measurement read 8/8 because it broke this rule; judged
  properly the same code was 7/8, and the remaining miss was real.

  `load/2` reads; `run/4` and `evaluate/2` are pure.
  """

  alias OpsCenter.Insight.CorrelateJob
  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Replay.Incidents
  alias OpsCenter.Insight.Scorer
  # B-5196: the replay only reads history; the read replica when it runs.
  alias OpsCenter.ReadRepo

  @band_rank %{"P1" => 1, "P2" => 2, "P3" => 3, "P4" => 4}
  @finding_fresh_s 30 * 60
  @finding_grace_s 15 * 60
  @changes_lookback_s 24 * 3600

  @doc """
  The whole replay: load, run, evaluate. `opts`: `step_s` (default 300),
  `incidents` (default `Incidents.all/0`).
  """
  @spec report(DateTime.t(), DateTime.t(), keyword()) :: map()

  # --- load ----------------------------------------------------------------

  def report(from, to, opts \\ []) do
    data = load(from, to)
    timeline = run(data, from, to, Keyword.get(opts, :step_s, 300))

    timeline
    |> evaluate(Keyword.get(opts, :incidents, Incidents.all()))
    |> Map.merge(%{
      from: from,
      to: to,
      step_s: Keyword.get(opts, :step_s, 300),
      situations: map_size(timeline)
    })
  end

  @doc "Read the history a replay over `[from, to]` needs, ready to `run/4`."
  @spec load(DateTime.t(), DateTime.t()) :: map()
  def load(from, to), do: from |> load_raw(to) |> prepare(from, to)

  @doc """
  The raw rows a replay needs (DB reads only, no correlator code). Exportable:
  `:erlang.term_to_binary/1` it on a prod node and `prepare/3` it elsewhere,
  so a CHANGED correlator can be measured against prod history without
  hot-swapping prod code.
  """
  @spec load_raw(DateTime.t(), DateTime.t()) :: map()
  def load_raw(from, to) do
    signals = alert_signals(to)
    ids = signals |> Enum.map(&alert_id/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    %{
      signals: signals,
      rows: alert_rows(ids),
      findings: findings(from, to),
      changes: change_signals(DateTime.shift(from, second: -@changes_lookback_s), to),
      graph: EntityGraph.load(),
      projects: CorrelateJob.project_info()
    }
  end

  @doc "Turn `load_raw/2` output into replay data (pure): episodes with their observations."
  @spec prepare(map(), DateTime.t(), DateTime.t()) :: map()
  def prepare(raw, from, to) do
    %{
      alert_episodes:
        raw.signals
        |> episodes()
        |> Enum.map(&attach_row(&1, raw.rows))
        |> Enum.filter(&overlaps?(&1, from, to)),
      findings: raw.findings,
      changes: raw.changes,
      graph: raw.graph,
      projects: raw.projects
    }
  end

  defp alert_signals(to) do
    %{rows: rows} =
      ReadRepo.query!(
        """
        SELECT kind, source_ref, entities, facts, observed_at FROM signals
        WHERE kind IN ('alert_fired', 'alert_resolved') AND observed_at <= $1
        ORDER BY observed_at
        """,
        [to],
        timeout: 60_000
      )

    Enum.map(rows, fn [kind, ref, entities, facts, at] ->
      %{
        kind: String.to_existing_atom(kind),
        source_ref: ref,
        entities: entities || [],
        facts: facts || %{},
        observed_at: utc(at)
      }
    end)
  end

  defp alert_rows([]), do: %{}

  defp alert_rows(ids) do
    %{rows: rows} =
      ReadRepo.query!(
        """
        SELECT id::text, alert_type, service_name, severity, category, message, metadata, status, resolved_at
        FROM alerts WHERE id::text = ANY($1)
        """,
        [ids],
        timeout: 60_000
      )

    Map.new(rows, fn [
                       id,
                       type,
                       service,
                       severity,
                       category,
                       message,
                       metadata,
                       status,
                       resolved_at
                     ] ->
      {id,
       %{
         alert_type: type,
         service_name: service,
         severity: severity,
         category: category,
         message: message,
         metadata: metadata || %{},
         status: status,
         resolved_at: utc(resolved_at)
       }}
    end)
  end

  defp findings(from, to) do
    slug =
      Map.new(ReadRepo.query!("SELECT id, slug FROM projects").rows, fn [id, s] ->
        {Ecto.UUID.cast!(id), s}
      end)

    %{rows: rows} =
      ReadRepo.query!(
        """
        SELECT id::text, project_id, rule_name, scope_key, severity, message, metadata, category,
               status, detected_at, updated_at, resolved_at, evidence
        FROM log_findings
        WHERE detected_at <= $2 AND coalesce(resolved_at, updated_at) >= $1
        """,
        [DateTime.shift(from, second: -@finding_fresh_s), to],
        timeout: 60_000
      )

    Enum.map(rows, fn [
                        id,
                        pid,
                        rule,
                        scope,
                        sev,
                        msg,
                        meta,
                        cat,
                        status,
                        detected,
                        updated,
                        resolved,
                        evidence
                      ] ->
      %{
        id: id,
        project_slug: pid && slug[Ecto.UUID.cast!(pid)],
        rule_name: rule,
        scope_key: scope,
        severity: sev,
        message: msg,
        metadata: meta || %{},
        category: cat,
        status: status,
        # --- episodes (pure) -----------------------------------------------------
        detected_at: utc(detected),
        updated_at: utc(updated),
        resolved_at: utc(resolved),
        evidence: evidence
      }
    end)
  end

  defp change_signals(from, to) do
    %{rows: rows} =
      ReadRepo.query!(
        "SELECT id::text, entities, facts, observed_at FROM signals WHERE kind = 'change' AND observed_at BETWEEN $1 AND $2",
        [from, to],
        timeout: 60_000
      )

    Enum.map(rows, fn [id, entities, facts, at] ->
      %{id: id, entities: entities || [], facts: facts || %{}, observed_at: utc(at)}
    end)
  end

  @doc """
  Pair `alert_fired` / `alert_resolved` signals (oldest first) into episodes
  per alert (pure). A fire while an episode is open continues it.
  """
  @spec episodes([map()]) :: [map()]
  def episodes(signals) do
    {done, open} =
      signals
      |> Enum.sort_by(& &1.observed_at, DateTime)
      |> Enum.reduce({[], %{}}, fn s, {done, open} ->
        case {s.kind, Map.get(open, s.source_ref)} do
          {:alert_fired, nil} ->
            {done, Map.put(open, s.source_ref, %{ref: s.source_ref, start: s.observed_at, signal: s})}

          {:alert_fired, _ep} ->
            {done, open}

          {:alert_resolved, nil} ->
            {done, open}

          {:alert_resolved, ep} ->
            {[Map.put(ep, :stop, s.observed_at) | done], Map.delete(open, s.source_ref)}
        end
      end)

    Enum.reverse(done, Enum.map(Map.values(open), &Map.put(&1, :stop, nil)))
  end

  defp attach_row(ep, rows) do
    row = Map.get(rows, alert_id(ep.signal))

    # An episode the signal store never saw close ends where the row says it did.
    stop =
      case {ep.stop, row} do
        {nil, %{status: "resolved", resolved_at: %DateTime{} = at}} ->
          if DateTime.after?(at, ep.start), do: at

        {stop, _} ->
          stop
      end

    ep |> Map.put(:stop, stop) |> Map.put(:observation, alert_observation(ep, row))
  end

  @doc false
  def alert_observation(ep, row) do
    s = ep.signal
    facts = s.facts
    projects = for "project:" <> p <- s.entities, do: p
    row = row || %{}

    meta =
      %{
        "server" => single(for("server:" <> x <- s.entities, do: x)),
        "databases" => for("database:" <> d <- s.entities, do: d),
        "advisory_ids" => for("advisory:" <> a <- s.entities, do: a),
        "cvss_score" => facts["cvss_score"],
        "in_execution_path" => facts["in_execution_path"]
      }
      |> Enum.reject(fn {_, v} -> v in [nil, []] end)
      |> Map.new()
      |> Map.merge(Map.get(row, :metadata, %{}))

    obs =
      Correlator.observation(%{
        id: alert_id(s),
        alert_type: facts["alert_type"] || row[:alert_type],
        service_name: row[:service_name] || facts["service_name"],
        severity: facts["severity"] || row[:severity],
        category: facts["category"] || row[:category],
        message: row[:message] || "",
        metadata: meta,
        # B-2486: the alert's own project is its identity; every other project
        # ref the signal carries arrived through the fan-out.
        owner_slug: meta["project_slug"],
        affected_slugs: projects,
        first_failed_at: ep.start,
        status: "active"
      })

    # The signal's entities are what the alert named AT THE TIME.
    %{obs | entities: Enum.uniq(obs.entities ++ s.entities)}
  end

  @doc """
  Step from `from` to `to` every `step_s`, correlate and score the board as it
  was, and fold each situation into a timeline keyed by situation key (pure).
  """
  @spec run(map(), DateTime.t(), DateTime.t(), pos_integer()) :: %{String.t() => map()}
  def run(data, from, to, step_s) do
    from
    |> Stream.iterate(&DateTime.shift(&1, second: step_s))
    |> Stream.take_while(&(DateTime.compare(&1, to) != :gt))
    # --- run (pure) ------------------------------------------------------------
    |> Enum.reduce(%{}, fn t, timeline ->
      data |> situations_at(t) |> Enum.reduce(timeline, &fold(&2, &1, t))
    end)
  end

  @doc "The scored situations of the board at `t` (pure)."
  @spec situations_at(map(), DateTime.t()) :: [map()]
  def situations_at(data, t) do
    findings =
      data.findings
      |> Enum.filter(&finding_open?(&1, t))
      |> Enum.map(&Correlator.log_finding_observation(&1, data.graph))

    finding_ids = MapSet.new(findings, &String.replace_prefix(&1.id, "lf-", ""))

    alerts =
      for ep <- data.alert_episodes,
          episode_open?(ep, t),
          not MapSet.member?(finding_ids, to_string(ep.observation.metadata["log_finding_id"])),
          do: ep.observation

    observations = alerts ++ findings
    by_ref = Map.new(observations, &{&1.ref, &1})
    since = DateTime.shift(t, second: -@changes_lookback_s)

    changes =
      Enum.filter(
        data.changes,
        &(DateTime.compare(&1.observed_at, since) != :lt and
            DateTime.compare(&1.observed_at, t) != :gt)
      )

    observations
    |> Correlator.correlate(data.graph, changes)
    |> Enum.map(fn s ->
      s = Map.put(s, :ownership, "unowned")
      Map.merge(s, Scorer.score(s, Enum.map(s.members, &by_ref[&1]), t, projects: data.projects))
    end)
  end

  defp episode_open?(%{start: start, stop: stop}, t) do
    DateTime.compare(start, t) != :gt and (is_nil(stop) or DateTime.before?(t, stop))
  end

  @doc false
  def finding_open?(f, t) do
    until =
      case f.resolved_at do
        %DateTime{} = r -> DateTime.shift(r, second: @finding_grace_s)
        nil -> DateTime.shift(f.updated_at || f.detected_at, second: @finding_fresh_s)
      end

    DateTime.compare(f.detected_at, t) != :gt and DateTime.compare(t, until) != :gt
  end

  # Each step appends a sample {t, band, entities}: an incident is judged on the
  # steps where a situation carried its entities INSIDE its window, never on a
  # band the situation reached on some other night.
  defp fold(timeline, s, t) do
    sample = {t, s.band, MapSet.new(s.entities ++ s.root_entities)}

    Map.update(
      timeline,
      s.key,
      %{
        key: s.key,
        rule: s.rule,
        title: s.title,
        projects: s.projects,
        first_seen: t,
        last_seen: t,
        best_band: s.band,
        max_score: s.score,
        samples: [sample]
      },
      fn e ->
        %{
          e
          | last_seen: t,
            best_band: better(e.best_band, s.band),
            max_score: max(e.max_score, s.score),
            samples: [sample | e.samples]
        }
      end
    )
  end

  # --- evaluate (pure) -----------------------------------------------------

  @doc """
  Score the timeline against the incidents (pure). For each incident, only the
  samples inside its window that carry one of its match sets count: the
  situations seen that way, the best band among those samples, and the minutes
  from the incident's start to the first sample at its expected band. Plus P1
  samples that match no real incident, per day.
  """
  @spec evaluate(%{String.t() => map()}, [map()]) :: map()
  def evaluate(timeline, incidents) do
    sits = Map.values(timeline)

    results =
      Enum.map(incidents, fn inc ->
        hits =
          for s <- sits,
              {t, band, ents} <- s.samples,
              in_window?(t, inc),
              matches_entities?(ents, inc),
              do: {s.key, t, band}

        target = if inc.expect == :noise, do: "P2", else: inc.expect

        reached =
          hits
          |> Enum.filter(fn {_, _, band} -> rank(band) <= rank(target) end)
          |> Enum.map(fn {_, t, _} -> t end)
          |> Enum.min(DateTime, fn -> nil end)

        keys = hits |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()

        %{
          name: inc.name,
          ticket: inc.ticket,
          expect: inc.expect,
          best_band: hits |> Enum.map(&elem(&1, 2)) |> Enum.min_by(&rank/1, fn -> nil end),
          situations: length(keys),
          minutes_to_band: reached && max(div(DateTime.diff(reached, inc.start), 60), 0),
          verdict: verdict(inc.expect, reached),
          keys: Enum.take(keys, 5)
        }
      end)

    real = Enum.reject(incidents, &(&1.expect == :noise))

    unexplained_p1 =
      for s <- sits,
          {t, "P1", ents} <- s.samples,
          not Enum.any?(real, &(in_window?(t, &1) and matches_entities?(ents, &1))),
          do: {s, t}

    first_per_key =
      unexplained_p1
      |> Enum.sort_by(&elem(&1, 1), DateTime)
      |> Enum.uniq_by(fn {s, _} -> s.key end)

    %{
      incidents: results,
      caught: Enum.count(results, &(&1.verdict == :caught)),
      missed: Enum.count(results, &(&1.verdict == :missed)),
      false_p1_per_day:
        unexplained_p1
        |> Enum.map(fn {s, t} -> {DateTime.to_date(t), s.key} end)
        |> Enum.uniq()
        |> Enum.frequencies_by(fn {d, _} -> Date.to_iso8601(d) end),
      false_p1: Enum.map(first_per_key, fn {s, t} -> %{key: s.key, title: s.title, at: t} end)
    }
  end

  @doc false
  def matches?(s, inc),
    do: Enum.any?(s.samples, fn {t, _b, ents} -> in_window?(t, inc) and matches_entities?(ents, inc) end)

  defp in_window?(t, inc), do: DateTime.compare(t, inc.start) != :lt and DateTime.compare(t, inc.stop) != :gt

  defp matches_entities?(ents, inc), do: Enum.any?(inc.match, fn set -> Enum.all?(set, &MapSet.member?(ents, &1)) end)

  defp verdict(:noise, nil), do: :quiet
  defp verdict(:noise, _), do: :false_alarm
  defp verdict(_, nil), do: :missed
  defp verdict(_, _), do: :caught

  @doc "A plain-text report (one line per incident, then false P1s)."
  @spec format(map()) :: String.t()
  def format(r) do
    lines =
      Enum.map(r.incidents, fn i ->
        String.pad_trailing(i.name, 32) <>
          " #{i.verdict |> to_string() |> String.pad_trailing(11)} best=#{i.best_band || "-"} " <>
          "to_#{if i.expect == :noise, do: "P2", else: i.expect}=" <>
          "#{if i.minutes_to_band, do: "#{i.minutes_to_band}m", else: "-"} situations=#{i.situations} (#{i.ticket})"
      end)

    Enum.join(
      [
        "replay #{r.from} .. #{r.to} step #{r.step_s}s: #{r.situations} situations; caught #{r.caught}, missed #{r.missed}"
        | lines
      ] ++
        ["false P1 per day: #{inspect(r.false_p1_per_day)}"] ++
        Enum.map(
          Enum.take(r.false_p1, 10),
          &"  P1 #{&1.at} #{&1.key} :: #{String.slice(&1.title || "", 0, 80)}"
        ),
      "\n"
    )
  end

  defp overlaps?(ep, from, to),
    do: DateTime.compare(ep.start, to) != :gt and (is_nil(ep.stop) or DateTime.compare(ep.stop, from) != :lt)

  defp alert_id(%{source_ref: "alerts:" <> id}), do: id
  defp alert_id(_), do: nil

  defp single([x]), do: x
  defp single(_), do: nil

  defp better(a, b), do: if(rank(b) < rank(a), do: b, else: a)
  defp rank(b), do: Map.get(@band_rank, b, 5)

  defp utc(nil), do: nil
  defp utc(%DateTime{} = d), do: d
  defp utc(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")
end

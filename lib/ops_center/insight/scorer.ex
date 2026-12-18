defmodule OpsCenter.Insight.Scorer do
  @moduledoc """
  B-2481 (agentic-soc P2): how important is a situation? Pure, versioned, and
  explainable.

  Severity on the board is a per-rule constant, so on 2026-11-04 an Ash
  cross-tenant takeover CVE ranked equal to a Bandit memory-amplification CVE,
  and a 118x error-rate spike sat at `info`. This scores the SITUATION (the
  correlator's group, B-2480) from facts code can read, and stores every factor
  so a score is reproducible from `factors` + `scorer_version`.

  ## Factors (each a value in 0..1, times a weight)

  Impact
    * `outage` — a project-attributed availability/database alert: critical 1.0,
      warning 0.5. A CRITICAL outage also sets a score floor (`@outage_floor`,
      P1): a site that is down outranks any advisory, however many projects
      carry it. The floor is recorded in `factors` (`"floor"`), so the score
      stays reproducible.
    * `security_class` — what an advisory lets an attacker do, read from the
      advisory text: tenancy break / auth / session / code execution = 1.0;
      denial of service / memory / crash = 0.5; any other advisory = 0.25.
    * `blast_radius` — distinct projects affected, saturating at 5.

  Likelihood / confidence
    * `cvss` — the advisory's CVSS score / 10, when the source carries one
      (most EEF advisories do not: 0, not a guess).
    * `in_execution_path` — the vulnerable artifact is on a code path we run.

  Urgency
    * `severity` — the worst member's board severity: critical 1, warning 0.5, info 0.2.
    * `anomaly_magnitude` — how far an error/latency spike is above its baseline:
      log10(ratio) / 2, so 10x = 0.5 and 100x = 1.0. Read from the facts when the
      rule records it, else from the rule's message ("118.0x baseline").

  Score = max(round(sum(weight × value) / sum(weights) × 100), floor), where
  floor is the largest `"floor"` any factor records (0 if none). Bands:
  P1 ≥ 55, P2 ≥ 28, P3 ≥ 18, else P4. Weights and bands are configurable
  (`config :ops_center, :insight_scorer`); bump `@version` whenever the
  formula, a factor's reading, or a default changes.

  Not yet scored (named in the ticket, owed data first): entity criticality /
  project tier, user-facing endpoint, independent-source agreement, SLO burn,
  age vs SLA, preceding change, known exploit, and the discounts (remediation in
  flight, acked with reason, maintenance window).
  """

  # v2 (2026-11-04, #289 review): `outage` factor + critical-outage P1 floor;
  # bands re-cut for the larger weight sum; `resource` dropped from @medium.
  # v3 (B-2491): `persistence` factor + a P2 floor for an error class that has
  # been on EVERY replica of a project for @persistence_floor_hours.
  # v4 (B-2493): `importance` + `user_facing` impact factors (Project data), and
  # the ownership multiplier — acked × 0.3, in_flight × 0.6 — applied BEFORE
  # floors, so a critical outage (or a persistence floor) still overrides it.
  # v6 (B-3226): `exploitation_evidence` is graded for edge scans — EdgeSignals
  # passes a path/status classification as a fact (2xx/5xx on a sensitive path
  # = 1.0, 404/403-only spray = 0.0); members without the fact keep 1.0.
  # Security observations now carry `projects` from their `project:` entities,
  # so blast_radius/importance contribute to edge-scan situations too.
  # v7 (B-3228): metric anomalies contribute anomaly_magnitude from their sigma
  # distance instead of scoring 0.
  # v8 (B-3227): `persistence` no longer scores 0 for single situations — age
  # falls back to the oldest member alert's first_failed_at (the situation's
  # first_seen_at) with a 72h ramp; the all-replicas P2 floor stays on the
  # shared_symptom path only.
  @version 8

  @default_weights %{
    "outage" => 30,
    "security_class" => 30,
    "blast_radius" => 15,
    "severity" => 20,
    "anomaly_magnitude" => 30,
    "cvss" => 10,
    "in_execution_path" => 5,
    "persistence" => 15,
    "importance" => 10,
    "user_facing" => 10,
    # B-2484: runtime security evidence with NO operator context — an
    # unknown-IP/unknown-key burst ("active exploitation evidence", the
    # original scope's urgency factor). A benign_change-stamped burst scores 0
    # on this factor AND takes the benign multiplier. Weighted at 25 so the
    # unknown burst clears the P2 band on its own (golden replay: 11-07 storm).
    "exploitation_evidence" => 25
  }

  # B-3224: a recorded deferral is deliberately discounted like an ack, but it
  # is a DIFFERENT state on the board and comes back at its review date.
  @ownership_multipliers %{"acked" => 0.3, "deferred" => 0.3, "in_flight" => 0.6}
  # B-2484: a security burst the operator context explains (known key + Ansible
  # change in the 10 min before) — the visudo lesson. Discounted, not silenced.
  @benign_multiplier 0.6
  @importance %{"critical" => 1.0, "standard" => 0.5, "low" => 0.0}

  @default_bands [{"P1", 55}, {"P2", 28}, {"P3", 18}]
  @outage_floor 55
  # A warning-level failure that has been continuous on every replica for this
  # long is an outage in all but name (2026-11-04: third_app nxdomain, 3d19h of
  # warnings). Floor it at P2.
  @persistence_floor_hours 2
  @persistence_floor 28
  @persistence_full_hours 6
  # B-3227: single-alert situations ramp three times slower — one ungrouped
  # warning a day old is noise; one open a week is a problem nobody looked at.
  @single_persistence_full_hours 72
  @outage_categories ~w(availability database)

  @high ~r/tenan|take ?over|takeover|privilege|auth(entication|orization)? bypass|bypass(es)? auth|session|remote code|\brce\b|arbitrary code|code execution|sql injection|account/i
  @medium ~r/denial[- ]of[- ]service|\bdos\b|memory|amplif|exhaust|crash|redos|unbounded|xss|cross-site|open redirect/i
  @ratio ~r/([0-9]+(?:\.[0-9]+)?)x baseline/

  def version, do: @version

  @doc "The weights in effect (config over defaults)."
  @spec weights() :: %{String.t() => number()}
  def weights, do: Map.merge(@default_weights, config(:weights, %{}))

  @doc """
  Score a situation from its member observations (`Correlator.observation/1`
  shapes). Returns `%{score, band, scorer_version, factors}` where each factor is
  `%{"name", "value", "weight", "contribution"}`.
  """
  @spec score(map(), [map()]) :: map()
  def score(situation, members, now \\ DateTime.utc_now(), opts \\ []) do
    weights = weights()
    projects = Keyword.get(opts, :projects, %{})
    involved = situation[:projects] || Enum.flat_map(members, & &1.projects)

    factors =
      Enum.map(
        [
          {"outage", outage(members)},
          {"security_class", security_class(members)},
          {"blast_radius", min((situation[:blast_radius] || 0) / 5, 1.0)},
          {"severity", severity(members)},
          {"anomaly_magnitude", anomaly_magnitude(members)},
          {"cvss", cvss(members)},
          {"in_execution_path", if(Enum.any?(members, &(&1.metadata["in_execution_path"] == true)), do: 1.0, else: 0.0)},
          {"persistence", persistence(situation, now).value},
          {"importance", importance(involved, projects)},
          {"user_facing", if(Enum.any?(involved, &get_in(projects, [&1, :user_facing])), do: 1.0, else: 0.0)},
          {"exploitation_evidence", exploitation_evidence(situation, members)}
        ],
        fn {name, value} ->
          weight = Map.get(weights, name, 0)
          value = Float.round(value / 1, 3)

          %{
            "name" => name,
            "value" => value,
            "weight" => weight,
            "contribution" => Float.round(value * weight, 2)
          }
        end
      )

    factors = Enum.map(factors, &floor_for(&1, persistence(situation, now)))

    total_weight = weights |> Map.values() |> Enum.sum()
    raw = factors |> Enum.map(& &1["contribution"]) |> Enum.sum()
    state = to_string(situation[:ownership] || "unowned")
    multiplier = Map.get(@ownership_multipliers, state, 1.0)

    # B-2484: an operator-explained security burst is discounted, not silenced.
    benign = benign_change?(members)
    multiplier = if benign, do: multiplier * @benign_multiplier, else: multiplier

    weighted = if total_weight > 0, do: round(raw / total_weight * 100 * multiplier), else: 0
    floor = factors |> Enum.map(&Map.get(&1, "floor", 0)) |> Enum.max(fn -> 0 end)
    score = max(weighted, floor)

    ownership = %{
      "name" => "ownership",
      "value" => multiplier,
      "weight" => 0,
      "contribution" => 0.0,
      "state" => state,
      "multiplier" => multiplier
    }

    ownership = if benign, do: Map.put(ownership, "benign_change", true), else: ownership

    %{score: score, band: band(score), scorer_version: @version, factors: factors ++ [ownership]}
  end

  # B-2484: does ANY member carry the correlate_job benign stamp?
  defp benign_change?(members) do
    Enum.any?(
      members || [],
      &((&1.metadata || %{})["benign_change"] == true)
    )
  end

  # The factor the owner's scope asked for: runtime security evidence with no
  # operator context is exploitation-grade; an operator-explained burst is not.
  # B-3226: when a member carries an explicit grade (EdgeSignals' scan
  # classification fact), use it — a 404/403-only spray is a crawler, not an
  # intrusion. Members WITHOUT the fact (Falco, sshd — runtime evidence by
  # definition) keep 1.0, and the grade is the MAX across security members, so
  # a scan that correlates with real runtime evidence still scores as one.
  # Non-security situations are 0.
  defp exploitation_evidence(_situation, members) do
    if Enum.any?(members, &(&1.alert_type == "security")) do
      if benign_change?(members) do
        0.0
      else
        members
        |> Enum.filter(&(&1.alert_type == "security"))
        |> Enum.map(&(((&1.metadata || %{})["exploitation_evidence"] || 1.0) / 1))
        |> Enum.max()
      end
    else
      0.0
    end
  end

  # A critical outage is P1 on its own (see moduledoc).
  defp floor_for(%{"name" => "outage", "value" => v} = f, _p) when v >= 1.0, do: Map.put(f, "floor", @outage_floor)

  defp floor_for(%{"name" => "persistence"} = f, %{hours: h, all_replicas: true}) when h >= @persistence_floor_hours,
    do: Map.merge(f, %{"floor" => @persistence_floor, "hours" => Float.round(h / 1, 2), "all_replicas" => true})

  defp floor_for(%{"name" => "persistence"} = f, %{hours: h} = p) when is_number(h),
    do: Map.merge(f, %{"hours" => Float.round(h / 1, 2), "all_replicas" => p.all_replicas})

  defp floor_for(f, _p), do: f

  @doc """
  B-2491: how long the situation's shared error class has been continuous, from
  its `shared_symptom` evidence (`first_seen`, `all_replicas`). Value grows
  linearly to 1.0 at 6 hours.

  B-3227: a situation with no `shared_symptom` edge (a `single`) ages from its
  `first_seen_at` (the oldest member alert's `first_failed_at`), ramping
  linearly to 1.0 at 72 hours, and never claims `all_replicas` — so the P2
  floor stays on the all-replicas case.
  """
  @spec persistence(map(), DateTime.t()) :: %{
          value: float(),
          hours: number() | nil,
          all_replicas: boolean()
        }
  def persistence(situation, now) do
    edges =
      for e <- situation[:evidence] || [],
          (e[:rule] || e["rule"]) == "shared_symptom",
          do: e[:numbers] || e["numbers"] || %{}

    with [_ | _] <- edges,
         firsts = edges |> Enum.map(& &1["first_seen"]) |> Enum.flat_map(&parse_time/1),
         [_ | _] <- firsts do
      # Whole hours: the factor (and the stored situation) changes at most once
      # an hour, so CorrelateJob's no-op write skip still holds (#296 review).
      hours = div(DateTime.diff(now, Enum.min(firsts, DateTime), :second), 3600)

      %{
        value: min(max(hours, 0) / @persistence_full_hours, 1.0),
        hours: max(hours, 0),
        all_replicas: Enum.any?(edges, &(&1["all_replicas"] == true))
      }
    else
      _ -> single_persistence(situation, now)
    end
  end

  # B-3227: no shared_symptom edge — age from the oldest member alert's
  # first_failed_at (the correlator already mins it into the situation's
  # first_seen_at). Whole-hour rounding kept: CorrelateJob's no-op write skip
  # depends on the factor changing at most once an hour.
  defp single_persistence(situation, now) do
    case parse_time(situation[:first_seen_at]) do
      [first | _] ->
        hours = div(DateTime.diff(now, first, :second), 3600)

        %{
          value: min(max(hours, 0) / @single_persistence_full_hours, 1.0),
          hours: max(hours, 0),
          all_replicas: false
        }

      _ ->
        %{value: 0.0, hours: nil, all_replicas: false}
    end
  end

  defp parse_time(%DateTime{} = t), do: [t]

  defp parse_time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> [t]
      _ -> []
    end
  end

  defp parse_time(_), do: []

  @doc """
  A user-facing service down: the worst project-attributed availability or
  database alert (critical 1.0, warning 0.5). Unattributed ones (a scraper box,
  a vendor feed) are excluded — they are not a site anyone is using.
  """
  @spec outage([map()]) :: float()
  def outage(members) do
    members
    |> Enum.filter(&(&1.category in @outage_categories and &1.projects != []))
    |> Enum.map(fn o ->
      case o.severity do
        "critical" -> 1.0
        "warning" -> 0.5
        _ -> 0.0
      end
    end)
    |> Enum.max(fn -> 0.0 end)
  end

  # The most important involved project: critical 1.0, standard 0.5, low 0.
  # A project with no data counts as standard.
  defp importance([], _projects), do: 0.5

  defp importance(involved, projects) do
    involved
    |> Enum.map(&Map.get(@importance, to_string(get_in(projects, [&1, :importance]) || "standard"), 0.5))
    |> Enum.max()
  end

  @doc "The band for a 0..100 score."
  @spec band(number()) :: String.t()
  def band(score) do
    Enum.find_value(config(:bands, @default_bands), "P4", fn {band, floor} ->
      if score >= floor, do: band
    end)
  end

  @doc "What an advisory lets an attacker do, from its text (0, 0.25, 0.5 or 1.0)."
  @spec security_class(String.t() | [map()]) :: float()
  def security_class(members) when is_list(members) do
    members
    |> Enum.map(&member_security_class/1)
    |> Enum.max(fn -> 0.0 end)
  end

  def security_class(text) when is_binary(text) do
    cond do
      Regex.match?(@high, text) -> 1.0
      Regex.match?(@medium, text) -> 0.5
      true -> 0.25
    end
  end

  # B-2484: a runtime security event's class is its severity — a CRITICAL
  # Falco hit is as serious as a code-execution advisory; a WARNING hit is a
  # denial-of-service-grade signal. Advisory members keep the text classes.
  defp member_security_class(%{alert_type: "security"} = member), do: severity_class(to_string(member.severity))

  defp member_security_class(member) do
    if advisory?(member), do: security_class(member.message), else: 0.0
  end

  defp severity_class("critical"), do: 1.0
  defp severity_class("warning"), do: 0.5
  defp severity_class(_), do: 0.0

  @doc """
  Strongest anomaly in the situation: log10(ratio)/2 for a log spike, or the
  sigma distance of a metric anomaly. B-3228: a sustained 100% swap against a
  62±7.5 baseline is ~5σ and must not score 0 just because the emitter never
  writes a `ratio` fact. Full at 6σ, so a 1σ blip stays negligible.
  """
  @spec anomaly_magnitude([map()]) :: float()
  def anomaly_magnitude(members) do
    members
    |> Enum.map(fn m -> sigma_distance(m) || ratio_magnitude(m) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.max(fn -> 0.0 end)
  end

  defp sigma_distance(o) do
    value = number(o.metadata["value"])
    median = number(o.metadata["median"])
    sigma = number(o.metadata["sigma"])

    if is_number(value) and is_number(median) and is_number(sigma) and sigma > 0 do
      min(abs(value - median) / sigma / 6.0, 1.0)
    end
  end

  defp ratio_magnitude(o) do
    case ratio(o) do
      nil -> nil
      r when r > 1 -> min(:math.log10(r) / 2, 1.0)
      _ -> 0.0
    end
  end

  defp ratio(o) do
    case number(o.metadata["ratio"] || o.metadata["spike_ratio"]) do
      nil ->
        case Regex.run(@ratio, o.message || "") do
          [_, r] -> number(r)
          _ -> nil
        end

      r ->
        r
    end
  end

  defp advisory?(o), do: o.metadata |> OpsCenter.Insight.Signals.advisory_ids() |> Enum.any?()

  defp severity(members) do
    members
    |> Enum.map(fn o ->
      case o.severity do
        "critical" -> 1.0
        "warning" -> 0.5
        "info" -> 0.2
        _ -> 0.0
      end
    end)
    |> Enum.max(fn -> 0.0 end)
  end

  defp cvss(members) do
    members
    |> Enum.map(&number(&1.metadata["cvss_score"]))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&min(&1 / 10, 1.0))
    |> Enum.max(fn -> 0.0 end)
  end

  defp number(n) when is_number(n), do: n / 1

  defp number(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp number(_), do: nil

  defp config(key, default), do: :ops_center |> Application.get_env(:insight_scorer, []) |> Keyword.get(key, default)
end

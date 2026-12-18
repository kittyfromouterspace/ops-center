defmodule OpsCenter.Insight.CorrelateJob do
  @moduledoc """
  B-2480: once a minute, correlate the open alert board into `situations`.

  Its own Oban job, deliberately NOT a step of `Jobs.MonitoringTick`: the tick
  is the alerting path and must not get slower or fail because the shadow
  correlator did. The work runs in a task bounded by `@timeout_ms`; on timeout
  the run is abandoned (logged) and the next minute tries again.

  Writer semantics, per situation `key` the correlator produced:

    * new key → create `:open`;
    * existing `:resolved` → reopen as `:open`;
    * existing `:open` / `:investigating` / `:dismissed` → refresh members and
      evidence, keep the status (a dismissal is the operator's call, not ours).

  A refresh whose only change would be `last_seen_at` is skipped, so a quiet
  board costs reads, not writes, and `last_seen_at` means "last changed".

  A NEW key that is really an old situation re-keyed with no new member (its
  primary rule or root entities changed, or an alert left) inherits the
  live and shadow verdicts of the vanishing situation that contains it. A
  re-key caused by a NEW alert joining is re-triaged instead.

  Every `:open` / `:investigating` situation the run did NOT produce is resolved.
  An empty board with a FAILED read is not "everything resolved": the run stops
  before writing if the alert read fails.
  """

  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 50]

  alias OpsCenter.Agent.Deferrals
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertAffectedProject
  alias OpsCenter.Domain.Project
  alias OpsCenter.Insight.ChangeSweep
  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Ownership
  alias OpsCenter.Insight.Scorer
  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Signals
  alias OpsCenter.Insight.Situation

  require Ash.Query
  require Logger

  @timeout_ms 20_000

  @impl Oban.Worker
  def perform(_job) do
    if enabled?() do
      task = Task.async(&run/0)

      case Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        {:exit, reason} -> Logger.warning("Insight.CorrelateJob crashed: #{inspect(reason)}")
        nil -> Logger.warning("Insight.CorrelateJob abandoned after #{@timeout_ms}ms")
      end
    end

    :ok
  end

  defp enabled?, do: Application.get_env(:ops_center, :insight_correlator, true) != false

  @doc "One correlation pass: read, correlate, persist. Returns `{:ok, counts}` or `{:error, reason}`."
  @spec run(keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts \\ []) do
    graph = Keyword.get_lazy(opts, :graph, &EntityGraph.load/0)

    now = Keyword.get(opts, :now, DateTime.utc_now())

    # Deploys and builds become :change signals first (idempotent), so this
    # run's change_proximity sees them.
    if Keyword.get(opts, :sweep_changes, true), do: ChangeSweep.run(now)

    with {:ok, observations} <- observations(now, graph) do
      by_ref = Map.new(observations, &{&1.ref, &1})

      situations =
        observations
        |> Correlator.correlate(graph, recent_changes(now))
        |> then(fn situations ->
          ctx = ownership_context(now)
          projects = project_info()

          Enum.map(situations, fn s ->
            members = Enum.map(s.members, &by_ref[&1])
            owned = Ownership.derive(members, ctx, now)
            s = Map.merge(s, %{ownership: owned.state, ownership_evidence: owned.evidence})
            Map.merge(s, Scorer.score(s, members, now, projects: projects))
          end)
        end)

      written = persist(situations, now)
      # B-2621 part 2: what a situation-based notifier would send (shadow only).
      _ = OpsCenter.Insight.SituationNotifier.run(now)
      {:ok, written}
    end
  end

  @doc """
  B-2493: what Insight.Ownership reads — live alert claims (with the project
  slug), action proposals from the last 7 days, and open ops-agent findings
  (BacklogItems in family `ops-agent-findings`). Empty lists on any read
  failure: ownership then degrades to `unowned`, never to a crash.
  """
  @spec ownership_context(DateTime.t()) :: Ownership.ctx()
  def ownership_context(now) do
    require Ash.Query

    slug = Map.new(Ash.read!(Project, authorize?: false), &{&1.id, &1.slug})
    since = DateTime.shift(now, week: -1)

    claims =
      OpsCenter.Domain.AlertClaim
      |> Ash.Query.filter(is_nil(released_at) and expires_at > ^now)
      |> Ash.read!(authorize?: false)
      |> Enum.map(&(&1 |> Map.from_struct() |> Map.put(:project_slug, slug[&1.project_id])))

    proposals =
      OpsCenter.Domain.AgentActionProposal
      |> Ash.Query.filter(inserted_at >= ^since and not is_nil(trigger_id))
      |> Ash.read!(authorize?: false)
      |> Enum.map(&Map.from_struct/1)

    findings =
      OpsCenter.Planning.BacklogItem
      |> Ash.Query.filter(family == "ops-agent-findings" and status in [:open, :design, :partial])
      |> Ash.read!(authorize?: false)
      |> Enum.map(&%{number: &1.number, source: &1.source})

    %{claims: claims, proposals: proposals, findings: findings}
  rescue
    e ->
      Logger.warning("Insight.CorrelateJob ownership_context failed: #{Exception.message(e)}")
      %{claims: [], proposals: [], findings: []}
  end

  @doc "B-2493: per-project scoring inputs — importance and whether it has a public domain."
  @spec project_info() :: %{String.t() => map()}
  def project_info do
    Project
    |> Ash.read!(authorize?: false)
    |> Map.new(fn p ->
      {p.slug,
       %{
         importance: p.importance,
         user_facing: Enum.any?([p.domain | p.domains || []], &public_domain?/1)
       }}
    end)
  rescue
    _ -> %{}
  end

  defp public_domain?(d), do: is_binary(d) and d != "" and not String.ends_with?(d, ".test")

  # change_proximity looks back 30 min from an alert's first_failed_at, and an
  # alert can have been open for hours — so the window is wider than the rule's.
  @changes_lookback_s 24 * 3600
  @changes_cap 1_000

  @doc "Recent `:change` signals, newest first (capped)."
  @spec recent_changes(DateTime.t()) :: [map()]
  def recent_changes(now) do
    require Ash.Query

    since = DateTime.shift(now, second: -@changes_lookback_s)

    Signal
    |> Ash.Query.filter(kind == :change and observed_at >= ^since)
    |> Ash.Query.sort(observed_at: :desc)
    |> Ash.Query.limit(@changes_cap)
    |> Ash.read!(authorize?: false)
  rescue
    e ->
      Logger.warning("Insight.CorrelateJob recent_changes failed: #{Exception.message(e)}")
      []
  end

  @doc "The open board as correlator observations (owner + affected project slugs attached)."
  @spec observations(DateTime.t(), map() | nil) :: {:ok, [map()]} | {:error, term()}
  def observations(now \\ DateTime.utc_now(), graph \\ nil) do
    with {:ok, alerts} <- Alert.open(authorize?: false),
         {:ok, projects} <- Ash.read(Project, authorize?: false),
         {:ok, links} <- Ash.read(AlertAffectedProject, authorize?: false) do
      slug = Map.new(projects, &{&1.id, &1.slug})
      affected = Enum.group_by(links, & &1.alert_id, &slug[&1.project_id])
      findings = log_findings(now, slug)
      finding_ids = MapSet.new(findings, &to_string(&1.id))

      enriched =
        alerts
        # B-2491: an alert escalated FROM a log finding we already observe is
        # the same thing twice — and the alert flaps every scanner window while
        # the finding (with hysteresis) does not. Keep the finding.
        |> Enum.reject(&MapSet.member?(finding_ids, to_string((&1.metadata || %{})["log_finding_id"])))
        |> Enum.map(fn a ->
          {a, Enum.reject(Enum.uniq([slug[a.project_id] | Map.get(affected, a.id, [])]), &is_nil/1)}
        end)

      seed_missing_signals(enriched)

      alert_observations =
        Enum.map(enriched, fn {a, slugs} ->
          a
          |> Map.from_struct()
          |> Map.merge(%{
            owner_slug: slug[a.project_id],
            affected_slugs: slugs,
            # B-3224: a recorded decision is an explicit ownership state on
            # the board, not a hidden ack that ages out silently.
            metadata: Map.put(a.metadata || %{}, "deferred", Deferrals.deferred?(a))
          })
          |> Correlator.observation()
        end)

      seed_missing_finding_signals(findings)

      metric_anomalies = metric_anomaly_signals(now)
      security = security_observations(now)

      {:ok,
       alert_observations ++
         Enum.map(findings, &Correlator.log_finding_observation(&1, graph)) ++
         Enum.map(metric_anomalies, &Correlator.metric_anomaly_observation(&1, graph)) ++
         security}
    end
  end

  # B-2483: sustained host-metric anomalies (emitted by MetricAnomalyScan at
  # most every @reassert_s while sustained) join the board as their own
  # observations. The freshness window is the re-assert period plus slack: a
  # sustained anomaly stays on the board between re-asserts, a quiet one ages
  # out and its situation resolves.
  @metric_anomaly_fresh_s 2 * 3600 + 10 * 60

  defp metric_anomaly_signals(now) do
    since = DateTime.shift(now, second: -@metric_anomaly_fresh_s)

    Signal
    |> Ash.Query.filter(kind == :metric_anomaly and observed_at >= ^since)
    |> Ash.Query.sort(observed_at: :desc)
    |> Ash.read!(authorize?: false)
    # A sustained series re-asserts within the window — one observation per ref.
    |> Enum.uniq_by(& &1.source_ref)
    # B-3228: the load detector emits both 5m and 15m windows for the same
    # host. They are one sustained condition, not two members of the queue.
    |> Enum.uniq_by(fn signal ->
      facts = signal.facts || %{}
      type = facts["metric_type"] || "metric"
      window = facts["window"]
      effective = if type == "load" and window in ["5m", "15m"], do: "load", else: window
      {signal.entities, type, effective}
    end)
  rescue
    _ -> []
  end

  # B-2484: recent security signals as observations, each STAMPED with the
  # benign_change hint when the operator context says "was it us": an access
  # from a KNOWN key (or a known operator IP) plus an Ansible change within
  # @benign_window_s BEFORE the event. The stamp is what the scorer discounts.
  @security_fresh_s 15 * 60
  # B-2801: edge_scan RE-EMITS hourly (its own cooldown), and the
  # edge_scan_burst rule needs consecutive rescans ALIVE as observations at
  # the same time to link them — a 15-min window guaranteed each rescan was
  # a fresh `single:` key, and the same IP re-notified every hour (165 churn
  # notifies the first night). The edge window spans the burst rule's 6h
  # window plus the scan cadence, so the burst forms and the key is stable.
  @edge_scan_fresh_s 7 * 3600
  @benign_window_s 10 * 60

  def security_observations(now) do
    edge_since = DateTime.shift(now, second: -@edge_scan_fresh_s)
    since = DateTime.shift(now, second: -@security_fresh_s)

    security =
      Signal
      |> Ash.Query.filter(kind == :security and (observed_at >= ^edge_since or observed_at >= ^since))
      |> Ash.Query.sort(observed_at: :desc)
      |> Ash.read!(authorize?: false)
      |> Enum.filter(fn signal ->
        facts_rule = signal.facts["rule"] || ""
        # Edge scans live 7h (see above); every other security signal 15 min.
        if facts_rule == "edge_scan",
          do: DateTime.compare(signal.observed_at, edge_since) != :lt,
          else: DateTime.compare(signal.observed_at, since) != :lt
      end)

    access = access_signals(now)
    changes = ansible_changes(now)
    known = known_fingerprints(now)

    Enum.map(security, fn signal ->
      signal
      |> Map.put(:metadata, %{
        "benign_change" => benign?(signal, access, changes, known)
      })
      |> Correlator.security_observation()
    end)
  end

  defp access_signals(now) do
    since = DateTime.shift(now, second: -@benign_window_s * 3)

    Signal
    |> Ash.Query.filter(kind == :access and observed_at >= ^since)
    |> Ash.read!(authorize?: false)
  rescue
    _ -> []
  end

  defp ansible_changes(now) do
    since = DateTime.shift(now, second: -@benign_window_s * 3)

    Signal
    |> Ash.Query.filter(kind == :change and observed_at >= ^since)
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&(&1.facts["change"] == "ansible"))
  rescue
    _ -> []
  end

  # A KNOWN operator key: explicitly allowlisted via config
  # (`config :ops_center, :operator_fingerprints`), or one our own access
  # store has seen on >= 3 distinct UTC days in the last 30 — an established
  # pattern, not a first-seen key.
  def known_fingerprints(now) do
    configured = Application.get_env(:ops_center, :operator_fingerprints, [])

    derived =
      Signal
      |> Ash.Query.filter(kind == :access and observed_at >= ^DateTime.shift(now, day: -30))
      |> Ash.Query.select([:facts, :observed_at])
      |> Ash.read!(authorize?: false)
      |> Enum.group_by(& &1.facts["fingerprint"])
      |> Enum.filter(fn {_fp, rows} ->
        rows |> Enum.map(&DateTime.to_date(&1.observed_at)) |> Enum.uniq() |> length() >= 3
      end)
      |> Enum.map(&elem(&1, 0))

    MapSet.new(Enum.reject(List.wrap(configured) ++ derived, &(&1 in [nil, ""])))
  rescue
    _ -> MapSet.new(List.wrap(Application.get_env(:ops_center, :operator_fingerprints, [])))
  end

  defp benign?(signal, access, changes, known) do
    at = signal.observed_at
    window_start = DateTime.shift(at, second: -@benign_window_s)

    known_access? =
      Enum.any?(access, fn a ->
        in_window?(a.observed_at, window_start, at) and
          (MapSet.member?(known, a.facts["fingerprint"]) or known_ip?(a.facts["source_ip"]))
      end)

    ansible? =
      Enum.any?(changes, fn c -> in_window?(c.observed_at, window_start, at) end)

    known_access? and ansible?
  end

  # A source IP is known-operator when the access store has seen it on >= 3
  # distinct days too (key lost/replaced; the operator is still the operator).
  defp known_ip?(ip) do
    if ip in [nil, ""] do
      false
    else
      since = DateTime.shift(DateTime.utc_now(), day: -30)

      Signal
      |> Ash.Query.filter(kind == :access and observed_at >= ^since)
      |> Ash.Query.select([:facts, :observed_at])
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&(&1.facts["source_ip"] == ip))
      |> Enum.map(&DateTime.to_date(&1.observed_at))
      |> Enum.uniq()
      |> length() >= 3
    end
  rescue
    _ -> false
  end

  defp in_window?(t, from, to), do: DateTime.compare(t, from) != :lt and DateTime.compare(t, to) != :gt

  # B-2491 hysteresis. A finding the scanner keeps re-detecting stays one
  # observation (it is updated in place, so `detected_at` is the persistence
  # clock). One that is still open but has not been re-detected for
  # @finding_fresh_s has gone quiet (the scanner only resolves scopes it saw
  # lines for), and one resolved less than @finding_grace_s ago is held, so a
  # single quiet 5-minute window does not split an incident into two.
  @finding_fresh_s 30 * 60
  @finding_grace_s 15 * 60

  @doc """
  B-2491: make every observed log finding citable. The scanner emits a
  `log_finding` signal when it CREATES a finding (B-2479), so one created
  before the signal store shipped has none — and situation members are cited
  by signal id. Idempotent: an existing signal for the source_ref is reused.
  """
  @spec seed_missing_finding_signals([map()]) :: non_neg_integer()
  def seed_missing_finding_signals([]), do: 0

  def seed_missing_finding_signals(findings) do
    require Ash.Query

    refs = Enum.map(findings, &"log_findings:#{&1.id}")

    have =
      Signal
      |> Ash.Query.filter(kind == :log_finding and source_ref in ^refs)
      |> Ash.Query.select([:source_ref])
      |> Ash.read!(authorize?: false)
      |> MapSet.new(& &1.source_ref)

    findings
    |> Enum.reject(&MapSet.member?(have, "log_findings:#{&1.id}"))
    |> Enum.map(fn f ->
      signal = Signals.log_finding(f, f.project_slug)
      Signals.emit(%{signal | facts: Map.put(signal.facts, "seeded", true)})
    end)
    |> length()
  rescue
    e ->
      Logger.warning("Insight.CorrelateJob seed_missing_finding_signals failed: #{Exception.message(e)}")

      0
  end

  @doc false
  def log_findings(now, slug_by_id) do
    require Ash.Query

    fresh = DateTime.shift(now, second: -@finding_fresh_s)
    grace = DateTime.shift(now, second: -@finding_grace_s)

    OpsCenter.Domain.LogFinding
    |> Ash.Query.filter(
      (status in [:new, :acknowledged] and updated_at >= ^fresh) or
        (status == :resolved and resolved_at >= ^grace)
    )
    |> Ash.read!(authorize?: false)
    |> Enum.map(&Map.put(Map.from_struct(&1), :project_slug, slug_by_id[&1.project_id]))
  rescue
    e ->
      Logger.warning("Insight.CorrelateJob log_findings failed: #{Exception.message(e)}")
      []
  end

  @doc """
  Make every open alert's CURRENT episode citable as a signal.

  Signals are emitted when an episode opens (B-2479), so an alert that was
  already open when the signal store shipped has none — and a situation's
  members are cited by signal id (B-2482). Any open alert with no `alert_fired`
  signal at or after its `first_failed_at` gets one, observed at
  `first_failed_at` and marked `"seeded" => true`. Idempotent: the next run finds it.
  """
  @spec seed_missing_signals([{map(), [String.t()]}]) :: non_neg_integer()
  def seed_missing_signals(enriched) do
    require Ash.Query

    refs = Enum.map(enriched, fn {a, _} -> "alerts:#{a.id}" end)

    latest =
      Signal
      |> Ash.Query.filter(kind == :alert_fired and source_ref in ^refs)
      |> Ash.read!(authorize?: false)
      |> Enum.group_by(& &1.source_ref, & &1.observed_at)
      |> Map.new(fn {ref, ts} -> {ref, Enum.max(ts, DateTime)} end)

    enriched
    |> Enum.reject(fn {a, _} -> covered?(latest["alerts:#{a.id}"], a.first_failed_at) end)
    |> Enum.map(fn {a, slugs} ->
      signal = Signals.alert_fired(a, slugs)
      Signals.emit(%{signal | facts: Map.put(signal.facts, "seeded", true)})
    end)
    |> length()
  rescue
    e ->
      Logger.warning("Insight.CorrelateJob seed_missing_signals failed: #{Exception.message(e)}")
      0
  end

  defp covered?(nil, _), do: false
  defp covered?(_, nil), do: true

  defp covered?(%DateTime{} = latest, %DateTime{} = first),
    do: DateTime.compare(latest, DateTime.truncate(first, :second)) != :lt

  @doc "Write one run's situations (see moduledoc for the lifecycle)."
  @spec persist([map()], DateTime.t()) :: map()
  def persist(situations, now) do
    {:ok, live} = Situation.open(authorize?: false)
    produced = MapSet.new(situations, & &1.key)
    # Live situations this run no longer produces: resolved below, and the
    # source a re-keyed situation inherits its disposition from.
    vanishing = Enum.reject(live, &MapSet.member?(produced, &1.key))

    written =
      Enum.reduce(situations, %{created: 0, refreshed: 0, reopened: 0, unchanged: 0}, fn s, acc ->
        attrs = attrs(s, now)

        case Situation.by_key(s.key, authorize?: false, not_found_error?: false) do
          {:ok, nil} ->
            attrs
            |> Map.merge(%{key: s.key, status: :open})
            |> Map.merge(inherited_verdicts(s, vanishing))
            |> Situation.create!(authorize?: false)

            Map.update!(acc, :created, &(&1 + 1))

          {:ok, %{status: :resolved} = row} ->
            Situation.refresh!(row, Map.put(attrs, :status, :open), authorize?: false)
            Map.update!(acc, :reopened, &(&1 + 1))

          {:ok, row} ->
            if changed?(row, attrs) do
              Situation.refresh!(row, attrs, authorize?: false)
              Map.update!(acc, :refreshed, &(&1 + 1))
            else
              Map.update!(acc, :unchanged, &(&1 + 1))
            end
        end
      end)

    resolved =
      vanishing
      |> Enum.map(&Situation.resolve!(&1, authorize?: false))
      |> length()

    Map.put(written, :resolved, resolved)
  end

  @doc """
  Has anything but `last_seen_at` changed? A still-open situation whose members,
  evidence and score are identical is not rewritten every minute, so
  `last_seen_at` means "last CHANGED", not "last seen".
  """
  @spec changed?(map(), map()) :: boolean()
  def changed?(row, attrs) do
    attrs
    |> Map.delete(:last_seen_at)
    |> Enum.any?(fn {field, value} -> normalize(Map.get(row, field)) != normalize(value) end)
  end

  # Compare DB-read values with freshly built ones: JSON-shaped maps/lists by
  # their JSON form (string keys either way), datetimes by instant, strings
  # trimmed (Ash trims string attributes on write).
  defp normalize(%DateTime{} = dt), do: DateTime.to_unix(dt, :microsecond)
  defp normalize(v) when is_binary(v), do: String.trim(v)
  defp normalize(v) when is_map(v) or is_list(v), do: v |> Jason.encode!() |> Jason.decode!()
  defp normalize(v), do: v

  @doc """
  The verdicts a NEW situation inherits when it is really an old one re-keyed:
  `%{disposition, shadow_disposition}` from a vanishing situation whose members
  INCLUDE every member of the new one (new ⊆ old) — its primary rule or root
  changed, or an alert left it, but nothing new joined.

  A situation a new alert joined is NOT inherited into: the new alert is new
  evidence, and a `noise` verdict on the old set must be re-triaged, not
  silently carried (#290 review). Among several candidates, the most recently
  seen wins.
  """
  @spec inherited_verdicts(map(), [map()]) :: %{
          disposition: String.t() | nil,
          shadow_disposition: String.t() | nil
        }
  def inherited_verdicts(s, vanishing) do
    members = MapSet.new(s.members)

    vanishing
    |> Enum.filter(&(is_binary(&1.disposition) or is_binary(Map.get(&1, :shadow_disposition))))
    |> Enum.filter(&(MapSet.size(members) > 0 and MapSet.subset?(members, MapSet.new(&1.members))))
    |> Enum.max_by(&(&1.last_seen_at && DateTime.to_unix(&1.last_seen_at, :microsecond)), fn ->
      nil
    end)
    |> case do
      nil ->
        %{disposition: nil, shadow_disposition: nil}

      row ->
        %{disposition: row.disposition, shadow_disposition: Map.get(row, :shadow_disposition)}
    end
  end

  defp attrs(s, now) do
    s
    |> Map.take([
      :title,
      :rule,
      :rules,
      :members,
      :root_entities,
      :entities,
      :projects,
      :blast_radius,
      :correlator_version,
      :first_seen_at,
      :score,
      :band,
      :scorer_version,
      :factors,
      :ownership,
      :ownership_evidence
    ])
    |> Map.put(:member_count, length(s.members))
    |> Map.put(:evidence, Enum.map(s.evidence, &stringify/1))
    |> Map.put(:last_seen_at, now)
  end

  defp stringify(edge), do: Map.new(edge, fn {k, v} -> {to_string(k), v} end)
end

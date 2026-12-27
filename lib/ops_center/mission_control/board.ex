defmodule OpsCenter.MissionControl.Board do
  @moduledoc """
  B-2495 phase (a): the three questions Mission Control answers first, in
  order: is anything broken for users, what needs me, and who is on it.

    * `status` — one line: the worst open situation band, the P1/P2 counts,
      how many things need a human, how many are in flight or paused, and
      which projects are down (an active `all_replicas_down` alert).
    * `situations` — the open situations P1–P3, ranked by SCORE regardless of
      ownership (an unowned P2 sits beside a needs_human P2, not under it),
      each with its why-line, ownership (B-2493) and sage's latest shadow
      verdict. P4 is a count.
    * `needs_you` — only what automation cannot do: proposals awaiting
      approval, proposals refused or errored at dispatch in the last 24 h
      (a `stale_target` failure is not a human's job — B-2493), situations that
      are `needs_human` or `stalled`, LIVE ops-agent findings, acks expiring
      within 24 h, unreviewed incidents, and ticket questions waiting for
      this user's answer (B-78; no message text here).

  **Findings are counted only while live** (B-2495 b). On 2026-11-07, 213
  findings were open and 161 were older than 7 days; nearly nothing closes them
  (B-2561), so counting every open one pinned the strip near 60. A finding
  counts when:

    * its trigger alert (`ops-agent:alert:<id>`) is still active or
      acknowledged, or
    * it was filed in the last `@live_days` days.

  The rest are `findings_older`, a number, not rows. A finding an open
  situation already used for its ownership (`ownership_evidence["findings"]`,
  B-2493) is not counted again: that situation is already in the situations
  list as needs_human.

  Phase (b) adds two bands:

    * `automation` — is the automation keeping up: live alert claims by phase
      (B-2492) with stalled ones flagged, builds and swaps in progress, and
      proposal outcomes over 7 days with `stale_target` failures separated
      from real refusals and errors (B-2493).
    * `changes` — what changed in 24 h: the `:change` signals (deploys,
      builds, config/secret/binding writes) newest first, failed builds
      inline, and the situations the correlator linked to a change
      (`change_proximity`).

  `load/2` reads (actor-scoped, crash-proof via SafeRead — a degraded read
  yields an empty section, never a 500); `assemble/2` is pure, so the shape is
  testable without a database. Nothing here re-derives a threshold an alert
  rule owns: every row is a situation, a proposal, a finding, an ack or an
  incident that already exists.
  """

  alias OpsCenter.Agent.ProposalOutcome
  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.AlertClaim
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.Incident
  alias OpsCenter.Domain.MetricHelpers
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Insight.Correlator
  alias OpsCenter.Insight.DispositionAgreement
  alias OpsCenter.Insight.EntityGraph
  alias OpsCenter.Insight.Ownership
  alias OpsCenter.Insight.Signal
  alias OpsCenter.Insight.Situation
  alias OpsCenter.Insight.SituationDisposition
  alias OpsCenter.Jobs.FindingJanitor
  alias OpsCenter.Maintenance.IncidentLink
  alias OpsCenter.MissionControl.FleetMap
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Inbox

  require Ash.Query

  @top_limit 12
  @list_limit 10
  @window_s 24 * 3600
  @band_rank %{"P1" => 1, "P2" => 2, "P3" => 3, "P4" => 4}
  @live_days 7
  @swap_live_hours 6

  @doc "Read everything the board needs, as `actor`. Never raises."
  @spec load(term(), DateTime.t()) :: map()
  def load(actor, now \\ DateTime.utc_now()) do
    since = DateTime.shift(now, week: -1)
    expiring = DateTime.shift(now, second: @window_s)

    situations = read(Situation, actor, action: :open)
    ids = Enum.map(situations, & &1.id)
    waiting = Inbox.waiting(actor)

    Map.merge(
      %{
        situations: situations,
        dispositions:
          if(ids == [],
            do: [],
            else:
              SituationDisposition
              |> Ash.Query.filter(situation_id in ^ids and mode == :shadow)
              |> Ash.Query.sort(inserted_at: :desc)
              |> read(actor)
          ),
        proposals:
          AgentActionProposal
          |> Ash.Query.filter(inserted_at >= ^since and status in [:awaiting_approval, :failed])
          |> Ash.Query.sort(inserted_at: :desc)
          |> Ash.Query.limit(200)
          |> read(actor),
        findings:
          BacklogItem
          |> Ash.Query.filter(family == "ops-agent-findings" and status in [:open, :design, :partial])
          |> Ash.Query.sort(inserted_at: :desc)
          |> Ash.Query.limit(1000)
          |> read(actor),
        open_alert_ids:
          Alert
          |> Ash.Query.filter(status in [:active, :acknowledged])
          |> Ash.Query.select([:id])
          |> read(actor)
          |> Enum.map(& &1.id),
        expiring_acks:
          Alert
          |> Ash.Query.for_read(:acknowledged)
          |> Ash.Query.filter(acknowledged_until <= ^expiring)
          |> read(actor),
        incidents: read(Incident, actor, action: :unreviewed),
        # B-5425: both lists from the one module the Inbox page reads, so the
        # counts here and there agree.
        questions: waiting.questions,
        assigned: Enum.filter(waiting.assigned, &(&1.assignment_state == :pending)),
        intents: read(ProjectIntent, actor),
        down_alerts:
          Alert
          |> Ash.Query.for_read(:active)
          |> Ash.Query.filter(alert_type == :all_replicas_down)
          |> read(actor)
      },
      load_automation(actor, now)
    )
  end

  # Phase (b) reads. Projects and servers are named via one read each instead
  # of a load per row.
  defp load_automation(actor, now) do
    since_7d = DateTime.shift(now, week: -1)
    since_24h = DateTime.shift(now, second: -@window_s)
    since_swap = DateTime.shift(now, hour: -@swap_live_hours)
    slugs = actor |> then(&read(Project, &1)) |> Map.new(&{&1.id, &1.slug})
    servers = actor |> then(&read(Server, &1)) |> Map.new(&{&1.id, &1.name})

    %{
      claims:
        AlertClaim
        |> Ash.Query.for_read(:live)
        |> read(actor)
        |> Enum.map(&Map.put(Map.from_struct(&1), :project_slug, slugs[&1.project_id])),
      proposal_outcomes:
        AgentActionProposal
        |> Ash.Query.filter(inserted_at >= ^since_7d)
        |> Ash.Query.select([:id, :status, :outcome])
        |> Ash.Query.limit(5000)
        |> read(actor),
      # Running builds live in BuildQueue (queued | building, with the step);
      # a BuildArtifact row only appears once a build FINISHES, so reading
      # artifacts here showed no build running, ever (fixed 2026-11-08).
      builds_rolling:
        BuildQueue
        |> Ash.Query.filter(status in [:queued, :building])
        |> Ash.Query.sort(inserted_at: :desc)
        |> Ash.Query.limit(20)
        |> read(actor)
        |> Enum.map(
          &%{
            project: slugs[&1.project_id],
            status: to_string(&1.status),
            step: &1.current_step,
            source_ref: &1.source_ref && String.slice(&1.source_ref, 0, 12),
            since: &1.step_started_at || &1.claimed_at || &1.inserted_at
          }
        ),
      swaps_open:
        SwapAttempt
        # Bounded by age: B-2488 (example_app swaps end `abandoned` / outcomes
        # unreliable) means a row can stay open with nothing behind it, and an
        # orphan must not pass for live work. Prod had none on 2026-11-07.
        |> Ash.Query.filter(is_nil(ended_at) and started_at >= ^since_swap)
        |> Ash.Query.sort(started_at: :desc)
        |> Ash.Query.limit(20)
        |> read(actor)
        |> Enum.map(
          &%{
            project: slugs[&1.project_id],
            server: servers[&1.server_id],
            placement: &1.placement_name || "default",
            phase: &1.phase && to_string(&1.phase),
            target_version: &1.target_version && String.slice(&1.target_version, 0, 12),
            started_at: &1.started_at
          }
        ),
      # Phase (c): the fleet map's inputs. The graph is unscoped like the
      # correlator's own (Mission Control is admin-only).
      fleet_graph: EntityGraph.load(),
      agreement: safe_agreement(),
      # Decommissioned hosts (status :offline, several hosts since 2026-06-17)
      # are not on the map; one the graph still sees replicas on would be.
      fleet_servers:
        Server
        |> read(actor)
        |> Enum.reject(&(&1.status == :offline))
        |> Enum.map(&%{name: &1.name}),
      fleet_metrics:
        MetricHelpers.recent_query()
        |> read(actor)
        |> Enum.map(
          &%{
            server: servers[&1.server_id],
            metric_type: &1.metric_type,
            value: &1.value,
            recorded_at: &1.recorded_at,
            labels: &1.labels
          }
        ),
      fleet_replicas:
        ReplicaState
        |> read(actor)
        |> Enum.map(
          &%{
            project: slugs[&1.project_id],
            server: servers[&1.server_id],
            psi: &1.psi_mem_some_avg10
          }
        ),
      changes:
        Signal
        |> Ash.Query.filter(kind == :change and observed_at >= ^since_24h)
        |> Ash.Query.sort(observed_at: :desc)
        |> Ash.Query.limit(200)
        |> read(actor),
      # Same blind spot: a build that fails before producing an artifact (a
      # reaped orphan, a toolchain error) exists only as a BuildQueue :failed row.
      failed_builds:
        BuildQueue
        |> Ash.Query.filter(status == :failed and updated_at >= ^since_24h)
        |> Ash.Query.sort(updated_at: :desc)
        |> Ash.Query.limit(@list_limit)
        |> read(actor)
        |> Enum.map(
          &%{
            project: slugs[&1.project_id],
            source_ref: &1.source_ref && String.slice(&1.source_ref, 0, 12),
            at: &1.finished_at || &1.updated_at,
            error: &1.error_message && String.slice(&1.error_message, 0, 160)
          }
        )
    }
  end

  @doc "Shape the board from loaded data (pure)."
  @spec assemble(map(), DateTime.t()) :: %{
          status: map(),
          situations: map(),
          needs_you: map(),
          automation: map(),
          changes: map(),
          fleet: [map()],
          agreement: map()
        }
  def assemble(raw, now \\ DateTime.utc_now()) do
    shadow = latest_shadow(raw.dispositions)

    # --- phase (b): automation at work ---------------------------------------
    ranked =
      raw.situations
      |> Enum.sort_by(&{-(&1.score || 0), band_rank(&1.band)})
      |> Enum.map(&situation_row(&1, shadow))

    {top, p4} = Enum.split_with(ranked, &(band_rank(&1.band) <= 3))

    needs_you = needs_you(raw, ranked, now)

    %{
      status: %{
        worst_band: ranked |> Enum.map(& &1.band) |> Enum.min_by(&band_rank/1, fn -> nil end),
        p1: Enum.count(ranked, &(&1.band == "P1")),
        p2: Enum.count(ranked, &(&1.band == "P2")),
        needs_you: needs_you.count,
        in_flight: Enum.count(ranked, &(&1.ownership == "in_flight")),
        paused: Enum.count(raw.intents, &(&1.paused == true)),
        projects_down: raw.down_alerts |> Enum.map(& &1.service_name) |> Enum.uniq() |> Enum.sort()
      },
      situations: %{
        # B-5404: every open situation, ranked (Alerts › Situations).
        all: ranked,
        top: Enum.take(top, @top_limit),
        more: max(length(top) - @top_limit, 0),
        p4_count: length(p4)
      },
      needs_you: needs_you,
      automation: automation(raw, now),
      changes: changes(raw, ranked),
      fleet:
        FleetMap.assemble(%{
          graph: Map.get(raw, :fleet_graph) || EntityGraph.empty(),
          servers: Map.get(raw, :fleet_servers, []),
          situations: raw.situations,
          metrics: Map.get(raw, :fleet_metrics, []),
          replicas: Map.get(raw, :fleet_replicas, [])
        }),
      agreement: agreement_summary(Map.get(raw, :agreement))
    }
  end

  # B-2620: the headline of sage-vs-owner agreement, plus the latest
  # disagreements (the full report is the `disposition_agreement` MCP tool).
  defp agreement_summary(nil), do: %{pairs: 0, agree: 0, rate: nil, owner_labels: 0, disagreements: []}

  defp agreement_summary(r) do
    %{
      pairs: r.pairs,
      agree: r.agree,
      rate: r.rate,
      owner_labels: r.owner_labels,
      disagreements:
        r.disagreements
        |> Enum.take(5)
        |> Enum.map(
          &%{
            situation_id: &1.situation_id,
            title: &1.title,
            rule: &1.rule,
            sage: to_string(&1.shadow.verdict),
            owner: to_string(&1.live.verdict),
            owner_note: &1.live.note
          }
        )
    }
  end

  defp automation(raw, now) do
    claims =
      raw
      |> Map.get(:claims, [])
      |> Enum.map(fn c ->
        %{
          id: c.id,
          project: c.project_slug,
          category: to_string(c.category),
          claimant: c.claimant,
          phase: Ownership.phase(c) || "claimed",
          state: Ownership.claim_state(c, now),
          claimed_at: c.claimed_at
        }
      end)
      |> Enum.sort_by(&{&1.state != "stalled", &1.project || "", &1.category})

    # --- phase (b): what changed ---------------------------------------------

    outcomes = Map.get(raw, :proposal_outcomes, [])

    failed =
      outcomes
      |> Enum.filter(&(&1.status == :failed))
      |> Enum.frequencies_by(&(&1.outcome |> ProposalOutcome.classify() |> to_string()))

    %{
      claims: %{
        rows: Enum.take(claims, @list_limit),
        total: length(claims),
        by_phase: Enum.frequencies_by(claims, & &1.phase),
        stalled: Enum.count(claims, &(&1.state == "stalled"))
      },
      builds: Enum.take(Map.get(raw, :builds_rolling, []), @list_limit),
      swaps: Enum.take(Map.get(raw, :swaps_open, []), @list_limit),
      proposals_7d: %{
        total: length(outcomes),
        executed: Enum.count(outcomes, &(&1.status == :executed)),
        awaiting: Enum.count(outcomes, &(&1.status == :awaiting_approval)),
        rejected: Enum.count(outcomes, &(&1.status == :rejected)),
        in_progress: Enum.count(outcomes, &(&1.status in [:approved, :executing])),
        failed_refused: Map.get(failed, "refused", 0),
        failed_error: Map.get(failed, "error", 0),
        failed_stale_target: Map.get(failed, "stale_target", 0)
      }
    }
  end

  @change_limit 40

  defp changes(raw, ranked) do
    rows =
      raw
      |> Map.get(:changes, [])
      |> Enum.map(&change_row/1)
      |> Enum.sort_by(& &1.at, {:desc, DateTime})

    %{
      rows: Enum.take(rows, @change_limit),
      total: length(rows),
      by_change: Enum.frequencies_by(rows, & &1.change),
      failed_builds: Map.get(raw, :failed_builds, []),
      linked_situations: ranked |> Enum.filter(& &1.change_linked) |> Enum.map(&Map.take(&1, [:id, :band, :title]))
    }
  end

  defp change_row(sig) do
    facts = sig.facts || %{}
    change = facts["change"] || "change"

    %{
      at: sig.observed_at,
      change: change,
      project: ref(sig.entities, "project"),
      server: ref(sig.entities, "server"),
      summary: change_summary(change, facts)
    }
  end

  defp change_summary("deploy", f) do
    phase = if f["phase"] == "ended", do: "ended #{f["outcome"]}", else: "started"

    "#{f["placement"] || "default"} #{f["previous_version"] || "?"} → #{f["target_version"] || "?"} (#{phase})"
  end

  defp change_summary("build", f), do: "artifact #{f["artifact"]} from #{f["source_ref"]}"

  defp change_summary(_kind, f) do
    subjects = f["subjects"] |> List.wrap() |> Enum.take(4) |> Enum.join(", ")
    String.trim("#{f["action"]} #{subjects}")
  end

  defp ref(entities, type) do
    prefix = type <> ":"

    Enum.find_value(entities || [], fn e ->
      is_binary(e) and String.starts_with?(e, prefix) and String.replace_prefix(e, prefix, "")
    end)
  end

  defp situation_row(s, shadow) do
    verdict = Map.get(shadow, s.id)

    %{
      id: s.id,
      key: s.key,
      band: s.band || "P4",
      score: s.score,
      title: s.title,
      rule: s.rule,
      projects: s.projects || [],
      blast_radius: s.blast_radius || 0,
      why: Correlator.why(s),
      ownership: s.ownership || "unowned",
      shadow_verdict: verdict && to_string(verdict.verdict),
      shadow_note: verdict && verdict.note,
      # B-2620: the owner's own LIVE verdict, if any.
      disposition: Map.get(s, :disposition),
      factors: s.factors || [],
      ownership_evidence: s.ownership_evidence || %{},
      change_linked: "change_proximity" in (s.rules || [s.rule]),
      first_seen_at: s.first_seen_at
    }
  end

  defp needs_you(raw, ranked, now) do
    recent = DateTime.shift(now, second: -@window_s)

    approvals =
      raw.proposals
      |> Enum.filter(&(&1.status == :awaiting_approval))
      |> Enum.map(
        &Map.put(
          proposal_row(&1),
          :incident,
          IncidentLink.context(&1.tool_name, Map.get(&1, :tool_args))
        )
      )

    refused =
      raw.proposals
      |> Enum.filter(&(&1.status == :failed and after?(&1.inserted_at, recent)))
      |> Enum.map(
        &Map.put(
          proposal_row(&1),
          :failure_class,
          &1.outcome |> ProposalOutcome.classify() |> to_string()
        )
      )
      |> Enum.reject(&(&1.failure_class == "stale_target"))

    situations = Enum.filter(ranked, &(&1.ownership in ["needs_human", "stalled"]))

    {findings, findings_older} = findings(raw, ranked, now)

    acks =
      raw.expiring_acks
      |> Enum.filter(&match?(%DateTime{}, &1.acknowledged_until))
      |> Enum.map(
        &%{
          id: &1.id,
          service_name: &1.service_name,
          alert_type: &1.alert_type,
          until: &1.acknowledged_until,
          reason: &1.ack_reason
        }
      )

    incidents =
      Enum.map(
        raw.incidents,
        &%{
          id: &1.id,
          scope_key: &1.scope_key,
          opened_at: &1.opened_at,
          severity: &1.severity_peak
        }
      )

    sections = %{
      approvals: approvals,
      refused: refused,
      situations: situations,
      findings: findings,
      expiring_acks: acks,
      incidents: incidents,
      questions:
        raw
        |> Map.get(:questions, [])
        |> Enum.map(&%{number: &1.item_number, title: &1.item_title, asked_at: &1.inserted_at}),
      # B-5425: tickets assigned to the viewer and not answered yet.
      assigned:
        raw
        |> Map.get(:assigned, [])
        |> Enum.map(&%{number: &1.number, title: &1.title, assigned_at: &1.assigned_at})
    }

    count = sections |> Map.values() |> Enum.map(&length/1) |> Enum.sum()

    sections
    |> Map.new(fn {k, v} -> {k, Enum.take(v, @list_limit)} end)
    |> Map.put(:findings_older, findings_older)
    |> Map.put(:count, count)
    |> Map.put(:counts, Map.new(sections, fn {k, v} -> {k, length(v)} end))
  end

  # Live findings as rows, the rest as a count; one a situation already owns
  # (its ownership evidence names it) is neither.
  defp findings(raw, ranked, now) do
    attached = ranked |> Enum.flat_map(&(&1.ownership_evidence["findings"] || [])) |> MapSet.new()
    open_alerts = Map.get(raw, :open_alert_ids, [])
    recent = DateTime.shift(now, day: -@live_days)

    {live, older} =
      raw.findings
      |> Enum.reject(&MapSet.member?(attached, &1.number))
      |> Enum.split_with(&(after?(&1.inserted_at, recent) or alert_open?(&1.source, open_alerts)))

    {Enum.map(live, &%{number: &1.number, title: &1.title, source: &1.source}), length(older)}
  end

  # The agent writes the alert id whole, as a prefix, or wrapped (`alert/<uuid>`);
  # match the UUID if there is one, else an 8+ character prefix.
  defp alert_open?("ops-agent:alert:" <> raw, open_ids) do
    key = FindingJanitor.alert_uuid(raw) || raw
    String.length(key) >= 8 and Enum.any?(open_ids, &String.starts_with?(&1, key))
  end

  defp alert_open?(_, _), do: false

  defp proposal_row(p) do
    %{
      id: p.id,
      tool_name: p.tool_name,
      scope_key: p.scope_key,
      risk_level: p.risk_level,
      diagnosis: p.diagnosis && String.slice(p.diagnosis, 0, 160),
      inserted_at: p.inserted_at,
      outcome: p.outcome && String.slice(p.outcome, 0, 160)
    }
  end

  # The newest shadow verdict per situation (rows arrive newest first).
  defp latest_shadow(dispositions) do
    Enum.reduce(dispositions, %{}, fn d, acc -> Map.put_new(acc, d.situation_id, d) end)
  end

  defp band_rank(band), do: Map.get(@band_rank, band, 5)

  defp after?(%DateTime{} = t, since), do: DateTime.compare(t, since) != :lt
  defp after?(_, _), do: false

  defp safe_agreement do
    DispositionAgreement.report()
  rescue
    _ -> nil
  end

  defp read(query, actor, opts \\ []) do
    case SafeRead.read(query, Keyword.put(opts, :actor, actor)) do
      {:ok, rows} -> rows
      _ -> []
    end
  rescue
    _ -> []
  end
end

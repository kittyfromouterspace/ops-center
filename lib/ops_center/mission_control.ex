defmodule OpsCenter.MissionControl do
  @moduledoc """
  Mission Control derivation — the NOW / SOON / ROLL-UP bands across all
  projects.

  Single source of truth for `OpsCenterWeb.MissionControlLive` AND the mobile
  read API (`GET /api/v1/mission-control`, B-158). The dashboard is a nested
  composite aggregate (bands → row lists → nested records + counts), which is
  why the API serves it through a plain controller rather than JSON:API
  (manifest §1.6 + B-158 transport-by-shape decision).

  Reads are actor-scoped: the operator's `User` flows into every read so the
  resource policies (`platform_role` / project membership) filter what they
  see. Reads are crash-proof (`SafeRead`) — a degraded Postgres yields a
  partial dashboard, never a 500.
  """

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectGitState
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.MissionControl.Board
  alias OpsCenter.PendingUpdates

  require Ash.Query

  @type dashboard :: %{
          projects: [struct()],
          rows: [map()],
          active_alerts: [struct()],
          project_summaries: [map()],
          mission_groups: [map()],
          now: map(),
          soon: map(),
          total_replicas: non_neg_integer(),
          status: map(),
          situations: map(),
          needs_you: map(),
          automation: map(),
          changes: map(),
          fleet: [map()],
          agreement: map(),
          release_line: map() | nil
        }

  @doc """
  The full Mission Control dashboard for `actor`.

  Returns the band aggregate consumed by the LiveView assigns and the mobile
  API payload. Every read is actor-scoped and crash-proof.
  """
  @spec dashboard(term()) :: dashboard()
  def dashboard(actor) do
    projects = safe(SafeRead.read(Project, actor: actor))
    intents = safe(SafeRead.read(ProjectIntent, actor: actor))
    replicas = safe(SafeRead.read(ReplicaState, actor: actor))
    artifacts = safe(SafeRead.read(BuildArtifact, actor: actor))
    servers = safe(SafeRead.read(Server, actor: actor))

    decisions =
      ReconcilerDecision
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(500)
      |> then(&safe(SafeRead.read(&1, actor: actor)))

    queue =
      BuildQueue
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(50)
      |> then(&safe(SafeRead.read(&1, actor: actor)))

    active_alerts = safe(SafeRead.read(Alert, action: :active, actor: actor))

    recent_deploys =
      Deployment
      |> Ash.Query.sort(started_at: :desc)
      |> Ash.Query.limit(100)
      |> then(&safe(SafeRead.read(&1, actor: actor)))

    project_by_id = Map.new(projects, &{&1.id, &1})
    rows = intent_rows(projects, intents, replicas, servers, artifacts, decisions)
    {pending, release} = pending_updates(actor, projects, intents, replicas, decisions)

    release_line =
      PendingUpdates.release_line(release, pending, Map.new(projects, &{&1.slug, &1.id}))

    project_summaries = build_project_summaries(projects, intents, rows, pending)
    now_band = build_now_band(rows, active_alerts)

    soon_band =
      build_soon_band(
        intents,
        artifacts,
        queue,
        decisions,
        project_by_id,
        recent_deploys,
        replicas,
        servers
      )

    # B-2495 phase (a): the new bands. The old keys stay for one release (the
    # mobile API serializes this same map).
    board = Board.assemble(Board.load(actor))

    %{
      status: board.status,
      situations: board.situations,
      needs_you: board.needs_you,
      automation: board.automation,
      changes: board.changes,
      fleet: board.fleet,
      agreement: board.agreement,
      # B-5112: the open platform release, step by step (nil when none).
      release_line: release_line,
      projects: projects,
      rows: rows,
      active_alerts: active_alerts,
      project_summaries: project_summaries,
      mission_groups: group_summaries(project_summaries),
      now: now_band,
      soon: soon_band,
      total_replicas: length(rows)
    }
  end

  @doc """
  B-2495 (b): the mission-group roll-up on its own, for `/missions`. The same
  rows and pills as `dashboard/1`'s `mission_groups`, without the dashboard's
  other reads. Actor-scoped; `only` narrows the projects further before
  grouping (the LiveView passes its membership filter), so a group's count and
  pill reflect only what the caller can see.
  """
  @spec mission_groups(term(), ([map()] -> [map()])) :: [map()]
  def mission_groups(actor, only \\ & &1) do
    projects = only.(safe(SafeRead.read(Project, actor: actor)))
    intents = safe(SafeRead.read(ProjectIntent, actor: actor))
    replicas = safe(SafeRead.read(ReplicaState, actor: actor))
    # Unscoped on purpose: servers only map an intent's server NAME to an id
    # here. A mission user's Server policy goes through legacy `vms` rows, and
    # a server missing from that read would make a healthy replica read
    # `:missing` and its mission DOWN. Intents and replicas stay actor-scoped.
    servers = safe(SafeRead.read(Server, authorize?: false))

    decisions = safe(SafeRead.read(PendingUpdates.recent_decisions_query(), actor: actor))

    rows = intent_rows(projects, intents, replicas, servers, [], [])
    {pending, _release} = pending_updates(actor, projects, intents, replicas, decisions)
    group_summaries(build_project_summaries(projects, intents, rows, pending))
  end

  # B-5112: what is on its way to each project (an open release, a newer
  # GitHub head, a reconciler hold), from what the caller already read plus
  # the open release and the GitHub heads.
  defp pending_updates(actor, projects, intents, replicas, decisions) do
    read = &safe(SafeRead.read(&1, actor: actor))
    release = PendingUpdates.open_release(read)

    pending =
      PendingUpdates.compute(
        %{
          projects: projects,
          intents: intents,
          replicas: replicas,
          decisions: decisions,
          release: release,
          git_states: read.(ProjectGitState)
        },
        DateTime.utc_now()
      )

    {pending, release}
  end

  # One row per (intent, replica server): the replica's state against its
  # intent. Artifacts and decisions only decorate the row.
  defp intent_rows(projects, intents, replicas, servers, artifacts, decisions) do
    project_by_id = Map.new(projects, &{&1.id, &1})
    server_by_name = Map.new(servers, &{&1.name, &1})
    replica_by_key = Map.new(replicas, &{{&1.project_id, &1.server_id}, &1})

    artifact_by_key =
      artifacts
      |> Enum.group_by(&{&1.project_id, &1.artifact_hash})
      |> Map.new(fn {k, [a | _]} -> {k, a} end)

    decision_by_key = group_latest(decisions, &{&1.project_id, &1.server_id})

    Enum.flat_map(intents, fn intent ->
      project = Map.get(project_by_id, intent.project_id)

      artifact =
        intent.desired_version &&
          Map.get(artifact_by_key, {intent.project_id, intent.desired_version})

      for server_name <- intent.replica_servers || [] do
        server = Map.get(server_by_name, server_name)
        replica = server && Map.get(replica_by_key, {intent.project_id, server.id})
        decision = server && Map.get(decision_by_key, {intent.project_id, server.id})

        state = replica_state(intent, replica)

        %{
          project: project,
          project_name: project && project.name,
          project_slug: project && project.slug,
          intent: intent,
          artifact: artifact,
          server_name: server_name,
          replica: replica,
          decision: decision,
          state: state
        }
      end
    end)
  end

  @doc """
  Collapse flat project summaries into the Mission Control top-level view (B-310):
  one **group row** per `mission_group` (rolled-up worst-member pill + member
  count + the member summaries for the expanded view) interleaved with the
  **ungrouped mission rows**, sorted worst-state-first then by name.

  Each row is `%{kind: :group | :mission, pill:, name:, …}`.
  """
  def group_summaries(project_summaries) do
    {grouped, ungrouped} = Enum.split_with(project_summaries, & &1.project.mission_group)

    group_rows =
      grouped
      |> Enum.group_by(& &1.project.mission_group)
      |> Enum.map(fn {family, members} ->
        %{
          kind: :group,
          family: family,
          name: titleize(family),
          pill: rollup_pill(members),
          count: length(members),
          members: Enum.sort_by(members, &pill_priority(&1.pill)),
          last_updated_at: members |> Enum.map(& &1.last_updated_at) |> Enum.max()
        }
      end)

    mission_rows =
      Enum.map(ungrouped, fn summary ->
        %{
          kind: :mission,
          summary: summary,
          pill: summary.pill,
          name: summary.project.name || summary.project.slug
        }
      end)

    Enum.sort_by(group_rows ++ mission_rows, &{pill_priority(&1.pill), String.downcase(&1.name)})
  end

  @doc """
  Assign a user to every mission in a product family (B-308 grouping convenience).

  Adds a `ProjectMembership` (with `role`) to each `Project` whose `mission_group`
  is `group_slug`, skipping missions where the user is already a member. Idempotent
  — re-running adds nothing. Returns `%{added, already, total}`.
  """
  def assign_user_to_group(group_slug, user_id, role, actor) do
    projects =
      Project
      |> Ash.Query.filter(mission_group == ^group_slug)
      |> then(&safe(SafeRead.read(&1, actor: actor)))

    project_ids = Enum.map(projects, & &1.id)

    existing =
      ProjectMembership
      |> Ash.Query.filter(user_id == ^user_id and project_id in ^project_ids)
      |> then(&safe(SafeRead.read(&1, actor: actor)))
      |> MapSet.new(& &1.project_id)

    to_add = Enum.reject(projects, &MapSet.member?(existing, &1.id))

    Enum.each(to_add, fn project ->
      ProjectMembership.add_member!(
        %{project_id: project.id, user_id: user_id, role: role},
        actor: actor
      )
    end)

    %{added: length(to_add), already: MapSet.size(existing), total: length(projects)}
  end

  # Worst member pill drives the group header (lower priority number = worse).
  defp rollup_pill(members), do: members |> Enum.min_by(&pill_priority(&1.pill)) |> Map.fetch!(:pill)

  defp titleize(slug) do
    slug |> String.split(~r/[-_]/) |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp safe({:ok, list}), do: list
  defp safe(_), do: []

  defp group_latest(list, key_fn) do
    Enum.reduce(list, %{}, fn item, acc -> Map.put_new(acc, key_fn.(item), item) end)
  end

  # State of a replica relative to its intent.
  defp replica_state(%{paused: true}, _), do: :paused
  defp replica_state(_intent, nil), do: :missing
  defp replica_state(_intent, %{health: :down}), do: :down

  defp replica_state(intent, %{health: :ok, observed_version: v}) do
    if v == intent.desired_version, do: :converged, else: :drift
  end

  defp replica_state(_intent, %{health: :degraded}), do: :degraded
  defp replica_state(_intent, %{health: :unknown}), do: :unknown
  defp replica_state(_intent, _), do: :unknown

  defp build_project_summaries(projects, intents, rows, pending) do
    intent_by_project = Map.new(intents, &{&1.project_id, &1})
    rows_by_project = Enum.group_by(rows, & &1.intent.project_id)

    projects
    |> Enum.map(fn project ->
      intent = Map.get(intent_by_project, project.id)
      project_rows = Map.get(rows_by_project, project.id, [])

      states = Enum.map(project_rows, & &1.state)
      project_pending = Map.get(pending, project.id)
      pill = pill(intent, states, project_pending)

      most_recent = [project.updated_at] ++ if intent, do: [intent.updated_at], else: []

      %{
        project: project,
        intent: intent,
        replica_count: length(project_rows),
        states: states,
        pill: pill,
        pending: project_pending,
        last_updated_at: Enum.max(most_recent)
      }
    end)
    |> Enum.sort_by(&pill_priority(&1.pill))
  end

  @doc """
  A project's roll-up pill from its intent, its replicas' states and what is
  pending for it (`OpsCenter.PendingUpdates`).

  B-5112: `:updating` replaces `:ok` when anything is on its way, and replaces
  `:drift` when the drift has a known reason that lifts by itself (an applied
  release step, a reconciler hold). Drift with no known reason stays `:drift`;
  down, paused and degraded are never hidden.
  """
  @spec pill(map() | nil, [atom()], map() | nil) :: atom()
  def pill(intent, states, pending) do
    cond do
      intent && intent.paused ->
        :paused

      Enum.any?(states, &(&1 in [:down, :missing])) ->
        :down

      Enum.any?(states, &(&1 == :drift)) ->
        if known_rollout?(pending), do: :updating, else: :drift

      Enum.any?(states, &(&1 in [:degraded, :unknown])) ->
        :warn

      intent == nil ->
        :no_intent

      states == [] ->
        :no_replicas

      pending != nil ->
        :updating

      true ->
        :ok
    end
  end

  defp known_rollout?(%{hold: hold}) when hold != nil, do: true
  defp known_rollout?(%{kind: :release, step: :applied}), do: true
  defp known_rollout?(_), do: false

  defp pill_priority(:down), do: 0
  defp pill_priority(:drift), do: 1
  defp pill_priority(:warn), do: 2
  defp pill_priority(:updating), do: 3
  defp pill_priority(:paused), do: 4
  defp pill_priority(:no_intent), do: 5
  defp pill_priority(:no_replicas), do: 6
  defp pill_priority(:ok), do: 7
  defp pill_priority(_), do: 8

  defp build_now_band(rows, alerts) do
    drift_rows = Enum.filter(rows, &(&1.state == :drift))
    down_rows = Enum.filter(rows, &(&1.state in [:down, :missing]))
    paused_rows = Enum.filter(rows, &(&1.state == :paused))

    # The card counts every active alert, so it must also LIST every active
    # alert — listing only the critical ones left the box blank with a non-zero
    # count whenever the active alerts were all warning/info-tier. Sort
    # severity-first so the most important show in the visible top-N.
    sorted_alerts = Enum.sort_by(alerts, &alert_severity_rank/1)

    %{
      drift: drift_rows,
      down: down_rows,
      paused: paused_rows,
      alerts: sorted_alerts,
      alert_tone: alert_tone(sorted_alerts),
      alert_count: length(alerts)
    }
  end

  defp alert_severity_rank(%{severity: :critical}), do: 0
  defp alert_severity_rank(%{severity: :warning}), do: 1
  defp alert_severity_rank(_), do: 2

  @doc """
  Tone string ("error"/"warning"/"info"/"success") for a set of alerts, keyed
  off the highest severity present. Public because the LiveView template uses
  it both for the band badge and per-alert inline.
  """
  def alert_tone([]), do: "success"

  def alert_tone(alerts) do
    cond do
      Enum.any?(alerts, &(&1.severity == :critical)) -> "error"
      Enum.any?(alerts, &(&1.severity == :warning)) -> "warning"
      true -> "info"
    end
  end

  defp build_soon_band(intents, artifacts, queue, decisions, project_by_id, recent_deploys, replicas, servers) do
    awaiting_artifact =
      intents
      |> Enum.filter(fn i ->
        i.desired_version &&
          not Enum.any?(artifacts, fn a ->
            a.project_id == i.project_id && a.artifact_hash == i.desired_version &&
              a.status == :ready
          end)
      end)
      |> Enum.map(fn i ->
        %{intent: i, project: Map.get(project_by_id, i.project_id)}
      end)

    partial_distribution =
      artifacts
      |> Enum.filter(fn a ->
        a.status == :ready and length(a.present_on_servers || []) < 2
      end)
      |> Enum.map(fn a ->
        %{artifact: a, project: Map.get(project_by_id, a.project_id)}
      end)
      |> Enum.take(20)

    queue_depth = Enum.count(queue, &(&1.status == :queued))
    building_count = Enum.count(queue, &(&1.status == :building))

    active_builds =
      queue
      |> Enum.filter(&(&1.status in [:building, :queued]))
      |> Enum.map(fn q ->
        %{queue: q, project: Map.get(project_by_id, q.project_id)}
      end)

    failed_builds_24h =
      queue
      |> Enum.filter(fn q ->
        (q.status == :failed and q.finished_at) &&
          DateTime.diff(DateTime.utc_now(), q.finished_at) < 86_400
      end)
      |> Enum.map(fn q -> %{queue: q, project: Map.get(project_by_id, q.project_id)} end)

    flapping =
      decisions
      |> Enum.take(200)
      |> Enum.filter(&(&1.decision in [:apply_version, :apply_config]))
      |> Enum.group_by(&{&1.project_id, &1.server_id})
      |> Enum.filter(fn {_, ds} -> length(ds) >= 3 end)
      |> Enum.map(fn {{pid, _sid}, [d | _]} ->
        %{decision: d, project: Map.get(project_by_id, pid)}
      end)
      |> Enum.take(10)

    failed_deploys_24h =
      recent_deploys
      |> Enum.filter(fn d ->
        d.status == :failed &&
          (d.started_at || d.completed_at) &&
          DateTime.diff(DateTime.utc_now(), d.completed_at || d.started_at) < 86_400
      end)
      |> Enum.map(fn d -> %{deploy: d, project: Map.get(project_by_id, d.project_id)} end)
      |> Enum.take(20)

    server_by_id = Map.new(servers, &{&1.id, &1})

    capacity_pressure =
      replicas
      |> Enum.filter(fn r ->
        disk_pct =
          if r.disk_total_mb && r.disk_total_mb > 0,
            do: r.disk_used_mb / r.disk_total_mb * 100,
            else: 0

        # B-117: prefer the host cgroup signal (mem_pct/1), guest fallback.
        mem_pct = ReplicaState.mem_pct(r) || 0

        disk_pct >= 75 or mem_pct >= 85
      end)
      |> Enum.map(fn r ->
        disk_pct =
          if r.disk_total_mb && r.disk_total_mb > 0,
            do: round(r.disk_used_mb / r.disk_total_mb * 100),
            else: 0

        mem_pct = round(ReplicaState.mem_pct(r) || 0)

        project = Map.get(project_by_id, r.project_id)
        server = Map.get(server_by_id, r.server_id)

        %{
          replica: r,
          project_slug: project && project.slug,
          server_name: server && server.name,
          disk_pct: disk_pct,
          mem_pct: mem_pct,
          max_pct: max(disk_pct, mem_pct)
        }
      end)
      |> Enum.sort_by(fn r -> r.max_pct end, :desc)

    %{
      awaiting_artifact: awaiting_artifact,
      partial_distribution: partial_distribution,
      queue_depth: queue_depth,
      building_count: building_count,
      active_builds: active_builds,
      failed_builds_24h: failed_builds_24h,
      failed_deploys_24h: failed_deploys_24h,
      flapping: flapping,
      capacity_pressure: capacity_pressure
    }
  end
end

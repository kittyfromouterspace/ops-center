defmodule OpsCenter.Drift do
  @moduledoc """
  The canonical drift derivation: per (project, server) desired-vs-observed
  state, reconciler decision, swap progress, resource pressure, and GitHub
  head drift.

  This is the single source of truth for `/drift` (`OpsCenterWeb.DriftLive`)
  AND the mobile read API (`GET /api/v1/drift`, B-158). The two MUST agree —
  manifest §1.6 makes `/drift` the canonical view, so a second derivation in
  the client is forbidden. The LiveView and the API both call `rows/1`.

  Reads are actor-scoped: pass the operator's `User` so the resource policies
  (`platform_role` / project membership) filter the rows. Reads are
  crash-proof — a degraded Postgres yields a partial table (the rows it could
  read), never a 500, because the drift view matters most during incidents.
  """

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Composition
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectGitState
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReconcilerDecision
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt

  require Ash.Query

  @type row :: %{optional(atom()) => term()}

  @doc """
  Every (project, server) drift row, sorted by `{project_slug, server_name}`.

  `actor` is the `User` whose policies scope the read. Pass `authorize?:
  false` semantics by giving a nil actor only from trusted internal callers —
  the LiveView and API always pass the current user.
  """
  @spec rows(term()) :: [row()]
  def rows(actor) do
    # Each read is wrapped — same lesson as Reconciler.Loop: if Postgres
    # is degraded we want a half-empty drift table that says "peers
    # unknown" rather than a 500 that gives the operator no signal at all.
    projects = safe_read(Project, actor)
    intents = safe_read(ProjectIntent, actor)
    replicas = safe_read(ReplicaState, actor)
    servers = safe_read(Server, actor)
    artifacts = safe_read(BuildArtifact, actor)
    decision_by_key = latest_decisions(actor)
    # B-012: index the open SwapAttempt rows per (project, server) so
    # we show real-time swap progress from the new resource. Replica
    # row's swap_* columns are kept as a fallback during the cutover
    # window — once they're dropped, only this map matters.
    open_attempts = safe_read(Ash.Query.filter(SwapAttempt, is_nil(ended_at)), actor)

    # B-410: index per (project, server, placement_name) so a co-located pair
    # (web + ingest on one host) shows two rows with their own decision / swap.
    open_attempt_by_key =
      Map.new(open_attempts, &{{&1.project_id, &1.server_id, &1.placement_name || "default"}, &1})

    git_states = safe_read(ProjectGitState, actor)
    git_state_by_project = Map.new(git_states, &{&1.project_id, &1})

    project_by_id = Map.new(projects, &{&1.id, &1})
    server_by_name = Map.new(servers, &{&1.name, &1})

    replica_by_key =
      Map.new(replicas, &{{&1.project_id, &1.server_id, &1.placement_name || "default"}, &1})

    artifact_by_key =
      artifacts
      |> Enum.group_by(&{&1.project_id, &1.artifact_hash})
      |> Map.new(fn {k, [a | _]} -> {k, a} end)

    intents
    |> Enum.flat_map(fn intent ->
      project = Map.get(project_by_id, intent.project_id)

      artifact =
        intent.desired_version &&
          Map.get(artifact_by_key, {intent.project_id, intent.desired_version})

      git_state = Map.get(git_state_by_project, intent.project_id)

      # B-410: one row per DESIRED placement `(server, placement_name)` — a
      # composition is authoritative (web@s4 + ingest@s4 → two rows on one host);
      # with none, the rolling replica_servers as the "default" placement
      # (byte-identical to the pre-B-410 per-server table).
      intent
      |> desired_placements(project)
      |> Enum.map(fn {server_name, placement_name} ->
        server = Map.get(server_by_name, server_name)
        key = server && {intent.project_id, server.id, placement_name}
        replica = key && Map.get(replica_by_key, key)

        decision = key && Map.get(decision_by_key, key)

        # B-012: the open SwapAttempt (or nil) — primary source for
        # swap phase/target/error/timing. Falls back to replica.swap_*
        # if no attempt row exists (transitional).
        attempt = key && Map.get(open_attempt_by_key, key)

        # Paused intents don't get reconciled, so no VM is started and no
        # ReplicaState row is posted — the absence is expected, not drift.
        # Render those with `:n_a`
        # health instead of `:missing`, so the badge stays neutral
        # and the row's "paused" Δ label is consistent with the rest
        # of the row's visual treatment. An unpaused intent without a
        # replica is still `:missing` — that's a real drift signal.
        health =
          cond do
            replica && replica.health -> replica.health
            intent.paused -> :n_a
            true -> :missing
          end

        %{
          project_slug: project && project.slug,
          desired_version: intent.desired_version,
          desired_config_hash: intent.desired_config_hash,
          artifact_status: artifact && artifact.status,
          server_name: server_name,
          # B-410: which VM slot on the host (e.g. "web" / "ingest"); "default"
          # for an un-composed project (one VM per host).
          placement_name: placement_name,
          observed_version: replica && replica.observed_version,
          observed_config_hash: replica && replica.observed_config_hash,
          health: health,
          last_heartbeat_at: replica && replica.last_heartbeat_at,
          last_apply_attempted_at: replica && replica.last_apply_attempted_at,
          paused: intent.paused,
          # B-052: VM resource telemetry. Computed percentages from
          # ReplicaState.disk_pct/1 and mem_pct/1 (nil-safe).
          disk_pct: replica && ReplicaState.disk_pct(replica),
          disk_used_mb: replica && replica.disk_used_mb,
          disk_total_mb: replica && replica.disk_total_mb,
          # B-117: VM memory pressure is the GUEST-reported figure (cgroup anon
          # over-reports for Firecracker — see ReplicaState.mem_pct/1).
          mem_pct: replica && ReplicaState.mem_pct(replica),
          mem_used_mb: replica && replica.mem_used_mb,
          mem_total_mb: replica && replica.mem_total_mb,
          # B-103: schema-migration lag, self-reported by the in-VM
          # heartbeat. nil = not reported (old lib / non-Ecto app).
          migrations_pending: replica && replica.migrations_pending,
          # B-117 Phase 2.5: ONE combined resource-health tile folding disk +
          # memory utilization and cgroup-PSI stall into a single
          # {level, breakdown} (worst-of color, full hover breakdown).
          resource_health: replica && ReplicaState.resource_health(replica),
          decision: decision && decision.decision,
          decision_reason: decision && decision.reason,
          # B-012: prefer the open SwapAttempt; fall back to replica
          # columns during the cutover window.
          swap_phase: (attempt && attempt.phase) || (replica && Map.get(replica, :swap_phase)) || :idle,
          swap_target_version:
            (attempt && attempt.target_version) ||
              (replica && Map.get(replica, :swap_target_version)),
          last_swap_error: (attempt && attempt.error) || (replica && Map.get(replica, :last_swap_error)),
          last_swap_phase_at:
            (attempt && attempt.last_phase_at) ||
              (replica && Map.get(replica, :last_swap_phase_at)),
          # B-064: GitHub head drift.
          # Only flag when we have a valid github_sha to compare against.
          # nil github_sha means "not yet polled" — don't show false drift.
          github_sha: git_state && git_state.github_sha,
          github_error: git_state && git_state.error,
          github_drift?:
            git_state && git_state.github_sha && intent.desired_source_ref &&
              git_state.github_sha != intent.desired_source_ref
        }
      end)
    end)
    |> Enum.sort_by(&{&1.project_slug, &1.server_name, &1.placement_name})
  end

  # B-410: the desired placement set for a project as `(server_name,
  # placement_name)` tuples — mirrors Reconciler.Loop.desired_placements/3 so
  # /drift shows exactly what the reconciler evaluates. A composition is
  # authoritative when present; otherwise the rolling replica_servers as the
  # "default" placement (byte-identical to the old per-server table).
  defp desired_placements(intent, project) do
    expanded =
      project && Composition.materialization_enabled?(project) && Composition.expand(project)

    case expanded do
      placements when is_list(placements) and placements != [] ->
        Enum.map(placements, &{&1.server_name, &1.name})

      _ ->
        # B-409: composition inert until materialization is switched on (the
        # cutover flag) — /drift mirrors the reconciler's rolling "default" set.
        Enum.map(intent.replica_servers || [], &{&1, "default"})
    end
  end

  # Most recent decision per (project, server, placement_name). One DB read; we
  # do the grouping in memory because the table is small in practice.
  defp latest_decisions(actor) do
    query =
      ReconcilerDecision
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.limit(500)

    case SafeRead.read(query, actor: actor) do
      {:ok, rows} ->
        Enum.reduce(rows, %{}, fn d, acc ->
          Map.put_new(acc, {d.project_id, d.server_id, d.placement_name || "default"}, d)
        end)

      _ ->
        %{}
    end
  end

  # Drift never crashes on a transient DB error — it renders a partial
  # view instead. The whole point of a drift dashboard is visibility
  # during incidents; a 500 during an incident is the worst time for it.
  defp safe_read(resource_or_query, actor) do
    case Ash.read(resource_or_query, actor: actor) do
      {:ok, rows} -> rows
      _ -> []
    end
  rescue
    _ -> []
  end
end

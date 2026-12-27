defmodule OpsCenterWeb.Api.V1.Serializer do
  @moduledoc """
  Wire serialization for the `/api/v1` mobile read API (B-158).

  The shared contexts (`OpsCenter.Drift`, `OpsCenter.MissionControl`) return
  Elixir maps with atom values, `DateTime`s, nested Ash structs, and a
  `resource_health` tuple. This module maps that into the JSON shapes the Expo
  client expects (`ops_center_mobile/lib/types.ts`): atoms encode to strings
  via Jason, `DateTime`s to ISO8601, the `resource_health` tuple to a 2-element
  array, and `github_drift?` is renamed to `github_drift`.

  Nested-struct serializers are nil-safe and use `Map.get/2` for columns that
  may be absent on a given resource version (e.g. the `swap_*` columns dropped
  from `ReplicaState` in B-012 — swap detail now lives on `SwapAttempt` and is
  only joined into the drift rows, not Mission Control replicas).
  """

  # ── Drift (flat projection) ──────────────────────────────────────────────

  @spec drift_row(map()) :: map()
  def drift_row(r) do
    %{
      project_slug: r.project_slug,
      desired_version: r.desired_version,
      desired_config_hash: r.desired_config_hash,
      artifact_status: r.artifact_status,
      server_name: r.server_name,
      observed_version: r.observed_version,
      observed_config_hash: r.observed_config_hash,
      health: r.health,
      last_heartbeat_at: r.last_heartbeat_at,
      last_apply_attempted_at: r.last_apply_attempted_at,
      paused: r.paused,
      disk_pct: r.disk_pct,
      disk_used_mb: r.disk_used_mb,
      disk_total_mb: r.disk_total_mb,
      mem_pct: r.mem_pct,
      mem_used_mb: r.mem_used_mb,
      mem_total_mb: r.mem_total_mb,
      resource_health: resource_health(r.resource_health),
      migrations_pending: r.migrations_pending,
      decision: r.decision,
      decision_reason: r.decision_reason,
      swap_phase: r.swap_phase,
      swap_target_version: r.swap_target_version,
      last_swap_error: r.last_swap_error,
      last_swap_phase_at: r.last_swap_phase_at,
      github_sha: r.github_sha,
      github_error: r.github_error,
      github_drift: Map.get(r, :github_drift?) == true
    }
  end

  defp resource_health(nil), do: nil
  defp resource_health({level, breakdown}), do: [level, breakdown]

  # ── Mission Control (nested aggregate) ───────────────────────────────────

  @spec mission_control(map()) :: map()
  def mission_control(d) do
    %{
      projects: Enum.map(d.projects, &project/1),
      rows: Enum.map(d.rows, &mc_row/1),
      active_alerts: Enum.map(d.active_alerts, &alert/1),
      project_summaries: Enum.map(d.project_summaries, &summary/1),
      # B-310: mission-group rollup. Flat consumers keep using `project_summaries`
      # (each `project` now also carries `mission_group`); `groups` is additive.
      groups: d.mission_groups |> Enum.filter(&(&1.kind == :group)) |> Enum.map(&group_rollup/1),
      now: now_band(d.now),
      soon: soon_band(d.soon),
      total_replicas: d.total_replicas,
      # B-2495 phase (a), additive: the old keys above stay for one release.
      status: Map.get(d, :status),
      # B-5404: `all` feeds Alerts › Situations; the wire shape stays top/more/p4_count.
      situations: d |> Map.get(:situations) |> drop_all(),
      needs_you: Map.get(d, :needs_you),
      # B-2495 phase (b), additive.
      automation: Map.get(d, :automation),
      changes: Map.get(d, :changes),
      # B-2495 phase (c), additive.
      fleet: Map.get(d, :fleet),
      # B-2620, additive.
      agreement: Map.get(d, :agreement)
    }
  end

  defp group_rollup(g) do
    %{
      family: g.family,
      name: g.name,
      pill: g.pill,
      count: g.count,
      member_slugs: Enum.map(g.members, & &1.project.slug)
    }
  end

  defp mc_row(r) do
    %{
      project: project(r.project),
      project_name: r.project_name,
      project_slug: r.project_slug,
      intent: intent(r.intent),
      artifact: artifact(r.artifact),
      server_name: r.server_name,
      replica: replica(r.replica),
      decision: decision(r.decision),
      state: r.state
    }
  end

  defp summary(s) do
    %{
      project: project(s.project),
      intent: intent(s.intent),
      replica_count: s.replica_count,
      states: s.states,
      pill: s.pill,
      pending: pending(Map.get(s, :pending)),
      last_updated_at: s.last_updated_at
    }
  end

  # B-5112: one flat shape for every kind of pending update.
  defp pending(nil), do: nil

  defp pending(p) do
    {step, waiting_for} =
      case Map.get(p, :step) do
        {:waiting_for, slug} -> {"waiting_for", slug}
        nil -> {nil, nil}
        step -> {Atom.to_string(step), nil}
      end

    %{
      kind: p.kind,
      label: p.label,
      version: Map.get(p, :version),
      step: step,
      waiting_for: waiting_for,
      sha: Map.get(p, :sha),
      hold: p.hold && %{decision: p.hold.decision, until: p.hold.until}
    }
  end

  defp now_band(n) do
    %{
      drift: Enum.map(n.drift, &mc_row/1),
      down: Enum.map(n.down, &mc_row/1),
      paused: Enum.map(n.paused, &mc_row/1),
      alerts: Enum.map(n.alerts, &alert/1),
      alert_tone: n.alert_tone,
      alert_count: n.alert_count
    }
  end

  defp soon_band(s) do
    %{
      awaiting_artifact: Enum.map(s.awaiting_artifact, &intent_project/1),
      partial_distribution: Enum.map(s.partial_distribution, &artifact_project/1),
      queue_depth: s.queue_depth,
      building_count: s.building_count,
      active_builds: Enum.map(s.active_builds, &queue_project/1),
      failed_builds_24h: Enum.map(s.failed_builds_24h, &queue_project/1),
      failed_deploys_24h: Enum.map(s.failed_deploys_24h, &deploy_project/1),
      flapping: Enum.map(s.flapping, &decision_project/1),
      capacity_pressure: Enum.map(s.capacity_pressure, &capacity/1)
    }
  end

  defp intent_project(%{intent: i, project: p}), do: %{intent: intent(i), project: project(p)}

  defp artifact_project(%{artifact: a, project: p}), do: %{artifact: artifact(a), project: project(p)}

  defp queue_project(%{queue: q, project: p}), do: %{queue: build_queue(q), project: project(p)}
  defp deploy_project(%{deploy: d, project: p}), do: %{deploy: deployment(d), project: project(p)}

  defp decision_project(%{decision: d, project: p}), do: %{decision: decision(d), project: project(p)}

  defp capacity(c) do
    %{
      project_slug: c.project_slug,
      server_name: c.server_name,
      disk_pct: c.disk_pct,
      mem_pct: c.mem_pct,
      max_pct: c.max_pct
    }
  end

  # ── Resource serializers (nil-safe) ──────────────────────────────────────

  defp project(nil), do: nil

  defp project(p) do
    %{
      id: p.id,
      name: p.name,
      slug: p.slug,
      mission_group: p.mission_group,
      updated_at: p.updated_at
    }
  end

  defp intent(nil), do: nil

  defp intent(i) do
    %{
      id: i.id,
      project_id: i.project_id,
      desired_version: i.desired_version,
      desired_config_hash: i.desired_config_hash,
      desired_source_ref: i.desired_source_ref,
      source_branch: i.source_branch,
      replica_servers: i.replica_servers,
      paused: i.paused,
      updated_at: i.updated_at
    }
  end

  defp replica(nil), do: nil

  defp replica(r) do
    %{
      id: r.id,
      project_id: r.project_id,
      server_id: r.server_id,
      health: r.health,
      observed_version: r.observed_version,
      observed_config_hash: r.observed_config_hash,
      last_heartbeat_at: r.last_heartbeat_at,
      last_apply_attempted_at: r.last_apply_attempted_at,
      disk_used_mb: r.disk_used_mb,
      disk_total_mb: r.disk_total_mb,
      mem_used_mb: r.mem_used_mb,
      mem_total_mb: r.mem_total_mb,
      migrations_pending: r.migrations_pending,
      # B-012: swap_* columns may be absent on ReplicaState — nil-safe.
      swap_phase: Map.get(r, :swap_phase),
      swap_target_version: Map.get(r, :swap_target_version),
      last_swap_error: Map.get(r, :last_swap_error),
      last_swap_phase_at: Map.get(r, :last_swap_phase_at)
    }
  end

  defp artifact(nil), do: nil

  defp artifact(a) do
    %{
      id: a.id,
      project_id: a.project_id,
      artifact_hash: a.artifact_hash,
      status: a.status,
      present_on_servers: a.present_on_servers
    }
  end

  defp decision(nil), do: nil

  defp decision(d) do
    %{
      id: d.id,
      project_id: d.project_id,
      server_id: d.server_id,
      decision: d.decision,
      reason: d.reason,
      metadata: d.metadata,
      inserted_at: d.inserted_at
    }
  end

  defp build_queue(nil), do: nil

  defp build_queue(q) do
    %{
      id: q.id,
      project_id: q.project_id,
      status: q.status,
      source_ref: q.source_ref,
      current_step: q.current_step,
      error_message: q.error_message,
      finished_at: q.finished_at
    }
  end

  defp deployment(nil), do: nil

  defp deployment(d) do
    %{
      id: d.id,
      project_id: d.project_id,
      version: d.version,
      status: d.status,
      error_message: d.error_message,
      started_at: d.started_at,
      completed_at: d.completed_at
    }
  end

  @doc "Alert wire shape (also used by the alerts read endpoint)."
  def alert(nil), do: nil

  def alert(a) do
    %{
      id: a.id,
      severity: a.severity,
      service_name: a.service_name,
      alert_type: a.alert_type,
      category: Map.get(a, :category),
      project_id: Map.get(a, :project_id),
      status: a.status,
      message: a.message,
      fired_at: a.first_failed_at || a.inserted_at,
      inserted_at: a.inserted_at
    }
  end

  # ── Me (identity + project access) ───────────────────────────────────────

  @doc """
  The `/api/v1/me` identity envelope: the caller plus their explicit project
  memberships. Atoms encode to strings via Jason; the ci_string email is
  flattened to a plain string.
  """
  @spec me(map(), [map()]) :: map()
  def me(user, memberships) do
    %{
      # B-3026: the phone client needs the id to join `operator:<user_id>`.
      # AshAuthentication uses email as the JWT subject (identity_field), so
      # the client cannot reliably derive the id from the token.
      id: user.id,
      email: to_string(user.email),
      platform_role: user.platform_role,
      status: user.status,
      projects: Enum.map(memberships, &me_project/1)
    }
  end

  defp me_project(m) do
    %{
      slug: m.project && m.project.slug,
      name: m.project && m.project.name,
      role: m.role
    }
  end

  defp drop_all(%{} = situations), do: Map.delete(situations, :all)
  defp drop_all(other), do: other
end

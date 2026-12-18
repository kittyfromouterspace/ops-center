defmodule OpsCenter.Monitoring.Rules.SchemaMigrationsLagging do
  @moduledoc """
  B-103: **a serving replica runs code ahead of its DB schema.**

  Evaluated by `MonitoringTick` every 60s. Flags any healthy, fresh
  replica reporting `migrations_pending > 0` — compiled-in Ecto
  migrations that never ran against the project's DB. `/health` cannot
  see this (correctly — playbook P6 forbids DB checks in /health), so
  without this rule the mismatch is invisible until a user hits a path
  touching a missing table: the 2026-06-06 cafemanager incident, where
  6 silently un-run migrations 500'd every login for days while the VM
  heartbeated `ok`.

  ## Quiet cases (by design)

    * `migrations_pending` nil — app hasn't reported (old ops_center_runtime,
      non-Ecto app, read failure). Unknown is not lag.
    * Replica `health` in `:down`/`:missing`/`:unknown`, or heartbeat
      stale — those belong to `AllReplicasDown`/`HeartbeatWatchdog`.
    * A swap in flight, or one that ended < #{div(300, 60)} min ago —
      the deploy pipeline runs `start_app → migrate → health_check`, so
      a brief pending>0 window during/right after a swap is normal.
      This is the "sustained" gate: lag must outlive the swap grace.

  ## Scope

  Per-replica (`{project_slug, server_name}`) — migrations run once per
  DB but the *report* is per-replica; both replicas lagging collapse
  into per-scope findings an operator reads together.

  Ships in `:shadow` until 2026-06-14; flip to active `:notify` after a
  clean week.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Monitoring.Finding

  require Ash.Query
  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :agent,
      action: :recycle_vm,
      note:
        "Recycle re-runs migrate on boot. Read the migrate error first: a cause that persists (e.g. an extension the app role cannot create) fails again - fix it, then recycle."
    }

  # A swap (and its migrate step) gets this long to settle before
  # pending>0 counts as lag. Mirrors the ticket's "> 5 min" window.
  @swap_grace_seconds 300
  # Heartbeats older than this say nothing about the *current* release.
  @heartbeat_fresh_seconds 120

  @impl true
  def runbook_path, do: "schema-migrations-lagging.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-06-14 00:00:00Z]

  @impl true
  def evaluate do
    now = DateTime.utc_now()

    with {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, projects} <- safe_read(Project),
         {:ok, servers} <- safe_read(Server) do
      lagging = Enum.reject(replicas, &skip?(&1, now))
      recent_swaps = recent_swap_pairs(lagging, now)
      slug_by_id = Map.new(projects, &{&1.id, &1.slug})
      name_by_id = Map.new(servers, &{&1.id, &1.name})

      findings(lagging, slug_by_id, name_by_id, recent_swaps)
    else
      _ -> []
    end
  end

  @doc """
  Pure core — `lagging` is the list of replicas that already passed
  `skip?/2` (pending > 0, healthy, fresh); `recent_swaps` is the
  MapSet of {project_id, server_id} pairs inside the swap grace
  window. Separated from `evaluate/0` so tests need no DB.
  """
  def findings(lagging, slug_by_id, name_by_id, recent_swaps) do
    lagging
    |> Enum.reject(&MapSet.member?(recent_swaps, {&1.project_id, &1.server_id}))
    |> Enum.map(fn replica ->
      slug = Map.get(slug_by_id, replica.project_id, "?")
      name = Map.get(name_by_id, replica.server_id, "?")

      %Finding{
        rule_module: __MODULE__,
        scope_key: "#{slug}/#{name}",
        severity: :warning,
        message:
          "#{slug}/#{name} serving with #{replica.migrations_pending} un-run DB " <>
            "migration(s) — code is ahead of the schema (version #{short(replica.observed_version)})",
        metadata: %{
          "project_slug" => slug,
          "server_name" => name,
          "migrations_pending" => replica.migrations_pending,
          "observed_version" => replica.observed_version,
          "recommended_action" =>
            "Run bin/migrate in the VM and inspect why the deploy's migrate step " <>
              "didn't apply (see runbook schema-migrations-lagging.md for the " <>
              "schema_migrations reconciliation recipe)."
        }
      }
    end)
  end

  @impl true
  def remediation_hint do
    "A replica is serving code that expects newer DB schema than exists. " <>
      "Inspect with bin/migrate inside the VM; if it dies on 'relation already exists', " <>
      "follow the schema_migrations reconciliation recipe in runbook schema-migrations-lagging.md. " <>
      "Once the cause is fixed, the agent action is an approved recycle_vm (B-1609): the boot re-runs migrate."
  end

  @doc """
  True when this replica says nothing actionable: no report (nil),
  no lag (0), not serving, or stale heartbeat. Public for tests.
  """
  def skip?(replica, now) do
    is_nil(replica.migrations_pending) or
      replica.migrations_pending <= 0 or
      replica.health in [:down, :missing, :unknown] or
      heartbeat_stale?(replica, now)
  end

  defp heartbeat_stale?(%{last_heartbeat_at: %DateTime{} = ts}, now),
    do: DateTime.diff(now, ts, :second) > @heartbeat_fresh_seconds

  defp heartbeat_stale?(_, _), do: true

  # Pairs with a swap open now or ended within the grace window. Only
  # queried for the already-flagged replicas, so the read stays tiny.
  defp recent_swap_pairs([], _now), do: MapSet.new()

  defp recent_swap_pairs(replicas, now) do
    cutoff = DateTime.shift(now, second: -@swap_grace_seconds)
    project_ids = replicas |> Enum.map(& &1.project_id) |> Enum.uniq()

    query =
      Ash.Query.filter(
        SwapAttempt,
        project_id in ^project_ids and (is_nil(ended_at) or ended_at > ^cutoff)
      )

    case safe_read(query) do
      {:ok, attempts} -> MapSet.new(attempts, &{&1.project_id, &1.server_id})
      _ -> MapSet.new()
    end
  end

  defp short(nil), do: "?"
  defp short(v), do: String.slice(v, 0, 12)
end

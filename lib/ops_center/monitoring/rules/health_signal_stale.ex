defmodule OpsCenter.Monitoring.Rules.HealthSignalStale do
  @moduledoc """
  B-247 (monitor-the-monitor): **the in-VM `/health` signal for a project that
  should be serving has gone stale** — `HealthChecker` stopped updating it.

  App-dead *paging* no longer depends on `HealthChecker` — that moved to the
  push-based [[AppHeartbeatStale]] (B-337, immune to a frozen checker). But the
  in-VM `/health` pull still feeds `/drift` + the SLI A burn-rate, so a frozen
  `HealthChecker` silently rots that data. Rather than guess at stale data, we
  convert "I can't see this app's health" into its own actionable signal: if a
  non-paused, `:http`-strategy project's latest `HealthCheck.checked_at` is older
  than `#{900}s`, the checker isn't covering it (it crashed, wedged, or the
  project has had no probeable replica for a long time — itself suspicious).
  `:notify`, not page: the app may well be fine; what's broken is our visibility
  into it. The frozen-checker class is exactly what burned us for two weeks in the
  2026-05-27 B-147 incident.

  ## Quiet by design

    * **Paused project** — not expected to serve, not probed.
    * **`:heartbeat`-strategy project** (e.g. build_agent) — has no HTTP `/health`;
      its truth is the heartbeat, so `HealthChecker` never probes it (no row).
    * **No `HealthCheck` row yet** — never probed (brand-new project); "never" is
      not "went stale". Skipped in v1 to avoid new-project noise.

  Ships in `:shadow` until 2026-06-25; flip to `:notify` after a clean week.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :gap, action: nil, note: "A frozen HealthChecker job needs a job-restart action."}

  # 15 missed 60s checks — genuinely frozen, not a transient blip / deploy gap.
  @stale_seconds 900

  @impl true
  def runbook_path, do: "health-signal-stale.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-06-25 00:00:00Z]

  @impl true
  def remediation_hint do
    "HealthChecker stopped updating this project's /health (no fresh check). " <>
      "Confirm the HealthChecker Oban job is running (its B-147 freeze ran 2 weeks); " <>
      "if the job is healthy, the project may have no probeable replica — check /drift."
  end

  @impl true
  def evaluate do
    now = DateTime.utc_now()

    with {:ok, checks} <- safe_read(HealthCheck),
         {:ok, projects} <- safe_read(Project),
         {:ok, intents} <- safe_read(ProjectIntent) do
      hc_by_project = http_check_by_project(checks)
      serving = serving_http_projects(intents, projects)

      findings(serving, hc_by_project, now)
    else
      _ -> []
    end
  end

  @doc """
  Pure core: `serving` is the list of projects that should be serving over HTTP
  (non-paused intent, `:http` strategy); `hc_by_project` maps project_id → its
  latest `:http` HealthCheck. Fire for each whose check exists but is stale.
  Separated from `evaluate/0` so tests need no DB.
  """
  def findings(serving, hc_by_project, now) do
    Enum.flat_map(serving, fn project ->
      case Map.get(hc_by_project, project.id) do
        %{checked_at: %DateTime{} = ts} = hc ->
          if DateTime.diff(now, ts, :second) > @stale_seconds,
            do: [build_finding(project, hc, now)],
            else: []

        # No check row → never probed; "never" is not "went stale" (see moduledoc).
        _ ->
          []
      end
    end)
  end

  defp build_finding(project, hc, now) do
    age_min = div(DateTime.diff(now, hc.checked_at, :second), 60)

    %Finding{
      rule_module: __MODULE__,
      scope_key: project.slug,
      severity: :warning,
      message:
        "#{project.slug} /health signal is STALE (#{age_min} min since last check) — " <>
          "monitoring is blind to this app's liveness",
      metadata: %{
        "project_slug" => project.slug,
        "last_checked_at" => DateTime.to_iso8601(hc.checked_at),
        "stale_minutes" => age_min,
        "recommended_action" => "Verify the HealthChecker Oban job is running; see runbook health-signal-stale.md."
      }
    }
  end

  defp http_check_by_project(checks) do
    checks
    |> Enum.filter(&(&1.check_type == :http and not is_nil(&1.project_id)))
    |> Map.new(&{&1.project_id, &1})
  end

  defp serving_http_projects(intents, projects) do
    serving_ids =
      intents
      |> Enum.reject(&Map.get(&1, :paused, false))
      |> MapSet.new(& &1.project_id)

    Enum.filter(projects, fn p ->
      MapSet.member?(serving_ids, p.id) and Map.get(p, :health_check_strategy) != :heartbeat
    end)
  end
end

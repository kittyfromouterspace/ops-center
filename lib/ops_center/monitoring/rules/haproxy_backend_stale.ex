defmodule OpsCenter.Monitoring.Rules.HaproxyBackendStale do
  @moduledoc """
  B-080: **a public domain returns 5xx while the project's app is healthy** —
  HAProxy is routing to a dead/stale backend.

  ## Why this exists

  After a swap (new hash-derived VM IP, old VM reaped) the loaded
  `haproxy.cfg` can keep pointing at the **old, reaped backend IP** →
  `be_<svc>/<NOSRV>` → 502/503 at the edge, even though
  `replica_states.observed_ip` already holds the correct new IP and the app
  is healthy. On 2026-06-03 this hit cafemanager, blog, and ops_center —
  three stale-backend 503 incidents in one day — and nothing surfaced it:
  the control plane saw a healthy replica and said nothing while users got
  5xx. Manifest §1.6 — the signal must be visible before users (or an
  operator) trip over it.

  ## Detection

  Distinct from `HAProxyDown` (which fires when the *health check* is
  critical — the app is genuinely down). This rule is the **complement**:
  the project has a fresh **healthy** replica (`health: :ok` with an
  `observed_ip`), yet its public domain's external HTTPS probe
  (`PublicEndpointStatus`, written by `PublicEndpointProbe`) returns a
  gateway 5xx (#{"502/503/504"}) on the latest probe and the one before it
  (two consecutive, to ignore a single blip). App up + edge 5xx = routing,
  not the app — the stale-backend class.

  ## Scope

  One finding per affected domain; `scope_key` is the domain. Cross-project
  (`MonitoringTick`, 1-minute cadence). Ships in shadow until #{"2026-06-11"},
  then routes `:notify`.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.PublicEndpointStatus
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :converger, action: nil, note: "HAProxyDeriver re-derives backends from replica observed_ip."}

  # Gateway-level 5xx HAProxy returns when a backend is down/missing
  # (NOSRV). 500 is excluded — that's an app-level error, not a routing one.
  @gateway_5xx [502, 503, 504]

  # The latest probe must be at least this recent for us to trust it.
  @probe_fresh_seconds 180

  # A replica counts as "app healthy" only with a fresh Fusebox heartbeat.
  @heartbeat_fresh_seconds 120

  # Consecutive 5xx probes required (probe cadence is 60s) — ignore a blip.
  @streak 2

  @recent_probe_limit 3

  @shadow_until ~U[2026-06-11 00:00:00Z]

  @impl true
  def runbook_path, do: "haproxy-backend-stale.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: @shadow_until

  @impl true
  def slo_id, do: "A"

  @impl true
  def remediation_hint do
    "App is healthy but the edge returns 5xx — HAProxy is routing to a stale backend (the " <>
      "2026-06-03 reaped-IP 503 class). Compare the loaded `be_<svc>` IP to the replica's " <>
      "`observed_ip` on /drift; force `HAProxyDeriver` to re-assemble + reload on BOTH servers " <>
      "(it's authoritative — check it's running and the reload took). See haproxy-backend-stale.md."
  end

  @impl true
  def evaluate do
    with {:ok, projects} <- safe_read(Project),
         {:ok, replicas} <- safe_read(ReplicaState) do
      now = DateTime.utc_now()
      healthy = healthy_project_ids(replicas, now)

      checks =
        for project <- projects, domain <- project_domains(project) do
          %{
            slug: project.slug,
            domain: domain,
            healthy?: MapSet.member?(healthy, project.id),
            statuses: recent_statuses(domain)
          }
        end

      findings(checks, now)
    else
      _ -> []
    end
  end

  @doc """
  Pure decision core: one finding per check whose project has a healthy
  replica AND whose domain shows a sustained gateway-5xx at the edge. A
  `check` is `%{slug, domain, healthy?, statuses}` where `statuses` is the
  recent `PublicEndpointStatus` rows newest-first. Split from `evaluate/0`
  so it is unit-testable without a database.
  """
  @spec findings([map()], DateTime.t()) :: [Finding.t()]
  def findings(checks, %DateTime{} = now) do
    checks
    |> Enum.filter(fn c -> c.healthy? and stale_backend?(c.statuses, now) end)
    |> Enum.map(&build_finding(&1, now))
  end

  # App up (fresh heartbeat, health :ok, has an observed_ip) → eligible.
  defp healthy_project_ids(replicas, now) do
    replicas
    |> Enum.filter(&healthy_replica?(&1, now))
    |> MapSet.new(& &1.project_id)
  end

  defp healthy_replica?(%{health: :ok, observed_ip: ip, last_heartbeat_at: %DateTime{} = ts}, now)
       when is_binary(ip) and ip != "" do
    DateTime.diff(now, ts, :second) <= @heartbeat_fresh_seconds
  end

  defp healthy_replica?(_, _now), do: false

  # Sustained gateway 5xx: the most-recent probe is fresh, and the latest
  # `@streak` probes are all 502/503/504.
  defp stale_backend?(statuses, now) do
    latest_fresh?(statuses, now) and gateway_5xx_streak?(statuses)
  end

  defp latest_fresh?([%{probed_at: %DateTime{} = ts} | _], now),
    do: DateTime.diff(now, ts, :second) <= @probe_fresh_seconds

  defp latest_fresh?(_, _now), do: false

  defp gateway_5xx_streak?(statuses) do
    streak = statuses |> Enum.take(@streak) |> Enum.map(& &1.status_code)
    length(streak) >= @streak and Enum.all?(streak, &(&1 in @gateway_5xx))
  end

  defp build_finding(check, now) do
    [latest | _] = check.statuses
    age = DateTime.diff(now, latest.probed_at, :second)

    %Finding{
      rule_module: __MODULE__,
      scope_key: check.domain,
      severity: :warning,
      message:
        "#{check.domain} (#{check.slug}) returns #{latest.status_code} at the edge while the app " <>
          "is healthy — HAProxy is routing to a stale backend (last probe #{age}s ago).",
      metadata: %{
        "slug" => check.slug,
        "domain" => check.domain,
        "status_code" => latest.status_code,
        "probed_age_s" => age
      }
    }
  end

  defp project_domains(project) do
    (List.wrap(project.domain) ++ List.wrap(project.domains))
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.uniq()
  end

  defp recent_statuses(domain) do
    case PublicEndpointStatus.recent_for_domain(domain, @recent_probe_limit, authorize?: false) do
      {:ok, rows} -> rows
      _ -> []
    end
  rescue
    _ -> []
  end
end

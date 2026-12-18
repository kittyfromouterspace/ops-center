defmodule OpsCenter.Monitoring.Rules.HAProxyDown do
  @moduledoc """
  Alert 5 from the proposal: **the public endpoint is failing for users.**

  Real users get 5xx / a dead connection at the edge. This is the most
  user-visible symptom after "all replicas down" — the VMs may be healthy but
  HAProxy is not routing to them, the TLS cert is expired, or the edge itself
  is down.

  ## Detection — the external probe (B-118)

  This rule fires off the **genuinely-external** probe: the `the db voter` witness
  prober POSTs `PublicEndpointStatus` rows tagged `vantage: :external` for every
  public domain (manifest §3.x / B-118). When a project's domain returns a
  sustained failure from outside the mesh — `@streak` consecutive `:error`
  probes (5xx or no connection), with the latest still fresh — the public
  endpoint is down for users and a human must look.

  Keying off the external vantage (not the in-cluster hairpin probe, and not the
  legacy `HealthCheck` table) means:

    * we see what users see, from off-cluster;
    * internal-only names the witness never probes (e.g. `build-agent.internal`)
      can never false-fire — they have no `:external` rows;
    * a freshness floor (`@probe_fresh_seconds`) means a stale row from a past
      outage cannot pin the alert. The pre-B-147 detection read `HealthCheck`,
      which `HealthChecker` had frozen on 2026-05-27 — a two-week-old `:critical`
      row pinned this page-tier alert across five projects for eight days. The
      external probe is live and self-expiring.

  B-255: the prober is **cache-busting** (unique query string + `no-cache`) so a
  CDN can't serve a cached 200 over a DOWN origin — the 2026-06-17 blog outage,
  where `blog.example.org` returned 467 cached 200s through an 8.5 h origin crash-loop and
  this rule never fired. The `:external` vantage therefore certifies *origin*
  reachability, not just edge/cache liveness. (The authoritative origin-liveness
  signal is the in-VM app-liveness signal [[AppHeartbeatStale]] (B-337); this is
  the off-cluster second opinion.)

  This subsumes the old `AppDownVmPresent` (B-072) page: "VM present, control
  plane green, app dead" surfaces here as an external 5xx while
  `HaproxyBackendStale` adds the routing-vs-app diagnostic at notify tier.

  ## Scope

  Per-project. `scope_key` is the project slug; the message names the failing
  domain(s).
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.PublicEndpointStatus
  alias OpsCenter.Monitoring.BurnRate
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "External probe failing: edge + app triage."}

  # Consecutive external :error probes before we page (prober cadence is 60s,
  # so ~3 min of sustained outside-visible failure — conservative for a page,
  # absorbs a single blip / brief swap window).
  @streak 3

  # The latest external probe must be at least this recent for us to act — a
  # stale row is not evidence of a current outage (the B-147 frozen-table
  # lesson). The witness probes every 60s; 180s allows 3 missed cycles.
  @probe_fresh_seconds 180

  @impl true
  def runbook_path, do: "haproxy-down.md"

  @impl true
  def slo_id, do: "A"

  @impl true
  def remediation_hint do
    "The public endpoint is failing from OUTSIDE the cluster (server3 external probe). " <>
      "Check HAProxy (services.d, backends, TLS certs), then whether the app is actually " <>
      "serving — compare to /drift: if the control plane shows the replica healthy, this is " <>
      "a routing/edge problem (see haproxy-backend-stale.md); if replicas are down too, see " <>
      "all-replicas-down.md."
  end

  @impl true
  def evaluate do
    case safe_read(Project) do
      {:ok, projects} ->
        now = DateTime.utc_now()

        projects
        |> Enum.filter(&has_domains?/1)
        |> Enum.flat_map(&build_finding(&1, now))

      _ ->
        []
    end
  end

  defp has_domains?(project), do: all_domains(project) != []

  defp all_domains(project) do
    [project.domain | project.domains || []]
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.uniq()
  end

  defp build_finding(project, now) do
    failing = Enum.filter(all_domains(project), &domain_failing_externally?(&1, now))

    if failing == [] do
      []
    else
      [
        %Finding{
          rule_module: __MODULE__,
          scope_key: project.slug,
          severity: :critical,
          message:
            "Public endpoint failing for #{project.slug} from outside the cluster " <>
              "(domains: #{Enum.join(failing, ", ")})",
          metadata:
            Map.merge(
              %{
                "project_slug" => project.slug,
                "failing_domains" => failing
              },
              burn_context(project.slug)
            )
        }
      ]
    end
  end

  # A domain is failing when its most-recent `@streak` *external* probes are all
  # `:error` and the latest is fresh.
  defp domain_failing_externally?(domain, now) do
    case recent_external(domain) do
      [latest | _] = rows when length(rows) >= @streak ->
        fresh?(latest, now) and Enum.all?(rows, &(&1.outcome == :error))

      _ ->
        false
    end
  end

  defp recent_external(domain) do
    case PublicEndpointStatus.recent_external_for_domain(domain, @streak, authorize?: false) do
      {:ok, rows} -> rows
      _ -> []
    end
  rescue
    _ -> []
  end

  defp fresh?(%{probed_at: %DateTime{} = ts}, now) do
    DateTime.diff(now, ts, :second) <= @probe_fresh_seconds
  end

  defp fresh?(_, _), do: false

  defp burn_context(slug) do
    case BurnRate.evaluate(:public_availability, slug, :page) do
      {:burning, rate, ctx} ->
        %{
          "burn_rate" => rate,
          "short_window_rate" => ctx.short_rate,
          "long_window_rate" => ctx.long_rate
        }

      :ok ->
        %{}
    end
  end
end

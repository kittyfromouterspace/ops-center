defmodule OpsCenter.Monitoring.PublicEndpointProbe do
  @moduledoc """
  In-cluster HTTPS probe for every domain in `ProjectIntent` — the
  **fallback** vantage.

  Runs as a GenServer (not an Oban job) so it maintains local state
  and can be supervised independently. Probes every domain every 60
  seconds — against `/health`, not the domain root (B-2836: the
  fleet-standard pre-router plug answers without redirects everywhere).

  ## Vantage and the external authority (B-118)

  This probe runs *inside* the cluster, so a public domain resolves to the
  host's own public IP and the request hairpins back through the local edge —
  it can report a site "down" that is perfectly reachable from outside, and a
  302/redirect was historically miscounted as a failure. It is therefore the
  **fallback**, not the source of truth.

  The authoritative vantage is the `the db voter` witness prober, which probes the
  public surface from genuinely outside the mesh and POSTs results to
  `POST /api/internal/probe-results` (tagged `vantage: :external`). When a
  fresh external result exists for a domain (≤ `@external_freshness_ms`), this
  probe **defers** — it neither emits telemetry nor records a status row, so
  the hairpin view can never override or contradict the honest external one.
  When the db voter goes silent, this probe resumes as best-effort coverage.

  ## Telemetry

  Each probe result emits:

      :telemetry.execute(
        [:ops_center, :probe, :https_result],
        %{duration_ms: duration, status_code: status},
        %{domain: domain, project_slug: slug, outcome: :ok | :error}
      )

  The `TelemetryHandler` routes this into SLI A (public availability).

  ## Results table

  `PublicEndpointStatus` (Tier 2) will persist the last N probe results
  per domain. For now results are telemetry-only; the HAProxyDown rule
  still uses HealthCheck as a proxy.
  """

  use GenServer

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.PublicEndpointStatus

  require Logger

  # Probe every 60 seconds
  @probe_interval_ms 60_000
  # Timeout for each HTTPS probe
  @probe_timeout_ms 10_000
  # If the external (the db voter) prober has reported a domain within this window,
  # defer to it entirely — the inside hairpin view is suppressed. Three external
  # cycles (prober runs every 60s) of silence before the fallback re-engages.
  @external_freshness_ms 180_000

  # Records that are NOT a web endpoint must never be HTTPS-probed (apex zones,
  # MTA-STS / DMARC / DKIM helper records, MX-only names). HTTPS-probing them
  # always "fails" and drives false `haproxy_backend_stale` (B-131 #3).
  # Overridable via `config :ops_center, :probe_skip_domains`. Default
  # (B-4729 scrub): this install's own public host — the control plane's
  # domain is an apex/redirect name, not a tenant web endpoint. No real
  # domain is baked in.
  defp default_skip_domains do
    case OpsCenter.Site.public_host() do
      host when is_binary(host) -> [host]
      _ -> []
    end
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Trigger an immediate probe cycle. Returns the list of results.
  """
  @spec probe_now() :: [%{domain: String.t(), outcome: atom(), duration_ms: integer()}]
  def probe_now do
    GenServer.call(__MODULE__, :probe_now, @probe_timeout_ms * 2)
  end

  @impl true
  def init(_opts) do
    # First probe on startup, then periodic
    Process.send_after(self(), :probe, 5_000)
    {:ok, %{timer: nil, last_results: []}}
  end

  @impl true
  def handle_call(:probe_now, _from, state) do
    results = do_probe()
    {:reply, results, %{state | last_results: results}}
  end

  @impl true
  def handle_info(:probe, state) do
    results = do_probe()
    timer = Process.send_after(self(), :probe, @probe_interval_ms)
    {:noreply, %{state | timer: timer, last_results: results}}
  end

  @impl true
  def terminate(_reason, state) do
    if state[:timer], do: Process.cancel_timer(state.timer)
    :ok
  end

  ## Private

  defp do_probe do
    domains = list_domains()
    now = DateTime.utc_now()

    Enum.map(domains, fn %{domain: domain, project_slug: slug} ->
      if external_fresh?(domain, now) do
        # The external (the db voter) vantage is authoritative and fresh — stay
        # silent so the hairpin view can't contradict it.
        :deferred_to_external
      else
        probe_and_record(domain, slug)
      end
    end)
  end

  defp probe_and_record(domain, slug) do
    result = probe_domain(domain)

    :telemetry.execute(
      [:ops_center, :probe, :https_result],
      %{
        duration_ms: result.duration_ms,
        status_code: result.status_code
      },
      %{
        domain: domain,
        project_slug: slug,
        outcome: result.outcome,
        vantage: :internal
      }
    )

    %{
      domain: domain,
      probed_at: DateTime.utc_now(),
      status_code: result.status_code,
      latency_ms: result.duration_ms,
      outcome: result.outcome,
      error: Map.get(result, :error),
      vantage: :internal
    }
    |> PublicEndpointStatus.record(authorize?: false)
    |> case do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("PublicEndpointProbe: failed to record status domain=#{domain} reason=#{inspect(reason)}")
    end

    result
  end

  # True when a fresh external (the db voter) probe result exists for the domain.
  defp external_fresh?(domain, now) do
    case PublicEndpointStatus.latest_external_for_domain(domain, authorize?: false) do
      {:ok, [%{probed_at: %DateTime{} = ts} | _]} ->
        DateTime.diff(now, ts, :millisecond) <= @external_freshness_ms

      _ ->
        false
    end
  rescue
    _ -> false
  end

  @doc """
  The domains we serve, as `%{domain:, project_slug:}`.

  Public since B-828 so the certificate check reads the SAME answer to "which
  domains do we serve" rather than deriving a second copy that is free to drift.
  """
  def list_domains, do: list_domains(:http)

  @doc """
  The domains we serve, as `%{domain:, project_slug:}`, filtered for a PURPOSE.

  * `:http` — names worth an uptime probe. Excludes non-web DNS records.
  * `:tls`  — names we terminate TLS for, i.e. names that need a valid
    certificate. A strictly larger set.

  **The two are not the same question, and conflating them cost six weeks of
  blindness (B-1000, 2026-08-08).** The apex name sits in the skip list
  because it is not worth an uptime probe — correct for `:http`, and it came in
  with B-118 for exactly that reason. But B-828's `CertExpiryCheck` then reused
  this function as "which domains do we serve", inherited the exclusion, and so
  never checked a name HAProxy terminates TLS for. `example.org` served a certificate
  that expired 2026-06-25 for ~6 weeks, on both edges, with `curl` failing
  outright — and `tls_certificate_expiring` had no row to fire on. The rule was
  fine; it was never given the domain.

  A domain that is not worth an HTTP probe can still need a certificate.
  """
  def list_domains(purpose) when purpose in [:http, :tls] do
    case Ash.read(ProjectIntent, authorize?: false) do
      {:ok, intents} ->
        intents
        |> Enum.flat_map(fn intent ->
          project =
            case Project.get(intent.project_id, authorize?: false) do
              {:ok, p} -> p
              _ -> nil
            end

          if project do
            (List.wrap(project.domain) ++ List.wrap(project.domains))
            |> Enum.reject(&is_nil/1)
            |> Enum.reject(&(&1 == ""))
            |> Enum.reject(&skip_domain?(&1, purpose))
            |> Enum.map(&%{domain: &1, project_slug: project.slug})
          else
            []
          end
        end)
        |> Enum.uniq_by(& &1.domain)

      {:error, reason} ->
        Logger.warning("PublicEndpointProbe: failed to read intents: #{inspect(reason)}")
        []
    end
  end

  # A wildcard (`*.zone`) is a HAProxy routing pattern (e.g. other_app's
  # `*.other.example.org` for community subdomains), not a probeable host — curl
  # of the literal `*.` returns 400, and `openssl s_client -servername '*.x'` is
  # equally meaningless. Excluded for BOTH purposes. NOTE (B-1000): the cert
  # behind a wildcard still expires and nothing watches it; probing the apex the
  # wildcard was issued for is the owed follow-up.
  #
  # A `_`-prefixed name is a DNS TXT helper (DKIM/DMARC); there is no listener
  # and no certificate. Excluded for both.
  defp skip_domain?(domain, purpose) when is_binary(domain) do
    unprobeable?(domain) or skip_for?(domain, purpose)
  end

  defp unprobeable?(domain) do
    String.starts_with?(domain, "*.") or String.starts_with?(domain, "_")
  end

  # `:http`-only exclusions. A non-web DNS record (apex, MTA-STS helper, MX-only
  # name) is not an HTTPS endpoint, so an uptime probe of it always "fails".
  # These names may still terminate TLS — hence they are NOT excluded for `:tls`.
  defp skip_for?(domain, :http) do
    # B-2839: `.internal` names are mesh-internal by construction — the
    # reserved private-use TLD, no public DNS answers them, so the probe
    # is a guaranteed nxdomain/econnrefused failure (build-agent.internal
    # produced ~a dozen counted transport errors a day). Uptime for these
    # is the in-VM health signal's job; certificate expiry is still checked.
    domain in Application.get_env(:ops_center, :probe_skip_domains, default_skip_domains()) or
      String.starts_with?(domain, "mta-sts.") or
      String.ends_with?(domain, ".internal")
  end

  defp skip_for?(_domain, :tls), do: false

  # B-2836: probe /health, not the domain root. `/health` is the fleet-standard
  # pre-router plug (`OpsCenter.Runtime.HealthPlug`), so it 200s WITHOUT redirects on
  # every live app, costs ~1KB instead of the root page's payload, and the
  # B-1740 edge ACL silences a successful /health in the access logs entirely.
  # Reachability semantics are unchanged: same domain → backend → app routing,
  # 200..399 counts as up.
  @doc false
  def probe_url(domain), do: "https://#{domain}/health"

  defp probe_domain(domain) do
    url = probe_url(domain)
    start = System.monotonic_time(:millisecond)

    try do
      # A redirect (3xx) means the edge is up and routing — count it reachable,
      # don't follow it. Only a connection failure or a 4xx/5xx is "down".
      case Req.get(url,
             connect_options: [timeout: @probe_timeout_ms],
             retry: false,
             redirect: false
           ) do
        {:ok, %{status: status}} when status in 200..399 ->
          %{
            domain: domain,
            outcome: :ok,
            status_code: status,
            duration_ms: System.monotonic_time(:millisecond) - start
          }

        {:ok, %{status: status}} ->
          %{
            domain: domain,
            outcome: :error,
            status_code: status,
            duration_ms: System.monotonic_time(:millisecond) - start
          }

        {:error, reason} ->
          %{
            domain: domain,
            outcome: :error,
            status_code: nil,
            duration_ms: System.monotonic_time(:millisecond) - start,
            error: inspect(reason)
          }
      end
    rescue
      e ->
        %{
          domain: domain,
          outcome: :error,
          status_code: nil,
          duration_ms: System.monotonic_time(:millisecond) - start,
          error: Exception.message(e)
        }
    end
  end
end

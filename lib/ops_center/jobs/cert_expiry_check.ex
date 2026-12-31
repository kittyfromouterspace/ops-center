defmodule OpsCenter.Jobs.CertExpiryCheck do
  @moduledoc """
  B-828: refresh observed TLS expiry for every domain we serve.

  Runs on a slow cron (every 6h). Certificates change on renewal, roughly every
  60 days — checking them at the monitoring tick's cadence would perform ~14,000
  needless handshakes a day and put network I/O on the tick B-447 has to bound.

  A row whose domain is no longer served is removed (B-100).

  Domain list comes from `PublicEndpointProbe.list_domains(:tls)` — the same
  source of truth as the uptime probe (Project `domain` + `domains`), but filtered
  for a DIFFERENT question. Deriving the list separately here would be a second
  copy of that fact, free to drift (the B-664/B-833 mistake); sharing the *filter*
  was its own bug.

  **`:tls`, not `:http` (B-1000).** "Worth an uptime probe" and "needs a valid
  certificate" are different questions with different answers. This job originally
  called `list_domains/0`, inheriting the probe's skip list — which excludes
  `example.org` by name because it is not a web endpoint worth polling. HAProxy
  terminates TLS for it regardless, so it served a certificate that expired
  2026-06-25 for ~6 weeks, on both edges, and this check had no row to alert on.
  A name excluded from probing can still need a cert; only wildcards and
  `_`-prefixed DNS helpers are excluded here.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Domain.CertificateStatus
  alias OpsCenter.Jobs.IssueCertificate
  alias OpsCenter.Monitoring.PublicEndpointProbe
  alias OpsCenter.Monitoring.TlsProbe

  require Logger

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 5)

  @impl Oban.Worker
  def perform(_job) do
    # B-1000: `:tls`, NOT the bare (`:http`) list. This job asks "which names do
    # we terminate TLS for", which is a strictly larger set than "which names are
    # worth an uptime probe" — `example.org` is excluded from the latter and served an
    # expired certificate for ~6 weeks because this call inherited that exclusion.
    domains = PublicEndpointProbe.list_domains(:tls)
    previous = existing_by_domain()

    results =
      Enum.map(domains, fn %{domain: domain, project_slug: slug} ->
        check_and_record(domain, slug, Map.get(previous, domain))
      end)

    failed = Enum.count(results, &(&1 == :error))
    dropped = drop_unserved(previous, domains)

    Logger.info(
      "CertExpiryCheck: #{length(results)} domain(s) checked, #{failed} failed" <>
        if(failed > 0, do: " (previous expiry retained for those)", else: "") <>
        if(dropped > 0, do: ", #{dropped} no longer served and removed", else: "")
    )

    :ok
  end

  # B-100: a status row belongs to a domain some project serves. When a domain
  # is changed or removed its row used to stay, with its last `checked_at`, and
  # `tls_certificate_expiring` reported "never read successfully (last attempt
  # Nh ago)" for ever — an age that reads like a probe that stopped retrying.
  #
  # Not with an empty list: `list_domains/1` answers `[]` when it cannot read
  # the intents, and a failed read must not wipe what we know.
  defp drop_unserved(_previous, []), do: 0

  defp drop_unserved(previous, domains) do
    served = MapSet.new(domains, & &1.domain)

    previous
    |> Enum.reject(fn {domain, _row} -> MapSet.member?(served, domain) end)
    |> Enum.count(fn {domain, row} ->
      case Ash.destroy(row, authorize?: false) do
        :ok ->
          true

        {:error, reason} ->
          Logger.warning("CertExpiryCheck: failed to remove #{domain}: #{inspect(reason)}")
          false
      end
    end)
  end

  defp check_and_record(domain, slug, prev) do
    now = DateTime.utc_now()

    probe = Application.get_env(:ops_center, :cert_probe_fun, &TlsProbe.check/1)

    case probe.(domain) do
      {:ok, not_after, issuer} ->
        write(domain, slug, not_after, issuer, now, nil)
        :ok

      # B-36: we serve another certificate for this name (HAProxy's default
      # when none was ever issued). Its expiry says nothing about this name,
      # so record none, and request one: IssueCertificate waits for DNS and
      # its unique window keeps a 6-hourly re-request from piling up.
      {:error, {:name_mismatch, _} = reason} ->
        write(domain, slug, nil, nil, now, inspect(reason))
        IssueCertificate.request(domain, slug)
        :error

      {:error, reason} ->
        # Carry the previous expiry forward. A transient failure must not erase
        # what we knew — otherwise one flaky check turns a healthy domain into
        # "expiry unknown" and the rule loses its signal precisely when the
        # network is misbehaving.
        write(domain, slug, prev && prev.not_after, prev && prev.issuer, now, inspect(reason))
        :error
    end
  end

  defp write(domain, slug, not_after, issuer, checked_at, error) do
    CertificateStatus.record(
      domain,
      %{
        not_after: not_after,
        issuer: issuer,
        project_slug: slug,
        checked_at: checked_at,
        error: error
      },
      authorize?: false
    )
  rescue
    e -> Logger.warning("CertExpiryCheck: failed to record #{domain}: #{Exception.message(e)}")
  end

  defp existing_by_domain do
    case Ash.read(CertificateStatus, authorize?: false) do
      {:ok, rows} -> Map.new(rows, &{&1.domain, &1})
      _ -> %{}
    end
  end
end

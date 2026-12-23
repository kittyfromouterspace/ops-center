defmodule OpsCenter.Jobs.IssueCertificate do
  @moduledoc """
  B-1335: issue a Let's Encrypt cert for ONE project domain, then record the
  fresh expiry into `CertificateStatus` — the same rows `CertExpiryCheck`
  maintains, so the `tls_certificate_expiring` rule and the API status endpoint
  see the new domain the moment it is issued (not up to 6h later).

  DNS-not-pointing-at-us yet is the EXPECTED failure right after an admin adds
  a domain: the organiser may still be changing registrar records. The worker
  records the error row and returns `{:error, :dns_not_resolved}` so Oban backs
  off and retries a bounded number of times. A re-POST of the domain re-enqueues
  (the unique window keeps a slow retry tail from piling up duplicates).

  ## B-1495: the retry window has to match what it is waiting for

  This worker shipped with `max_attempts: 6` on Oban's default backoff, which
  measured 145 SECONDS end to end for `fertil.pt` (jobs 2376341/2376342, all six
  attempts between 07:17:04 and 07:19:28). Nothing about a registrar record
  propagating happens in two and a half minutes, so the one failure mode the
  moduledoc calls EXPECTED was also the one the schedule could not survive — an
  organiser who pointed DNS ten minutes later got a discarded job and no cert.

  `backoff/1` below grows quadratically to a 1-hour cap; with 10 attempts that
  spans roughly five and a half hours. The wait is free: `dns_ready?/1` gates
  before certbot runs, so a retry against an unpropagated name costs one DNS
  lookup and never touches Let's Encrypt's rate limit. The unique window is
  widened to cover that whole tail — at 30 minutes a re-POST against a job still
  retrying would have started a SECOND certbot for the same domain and the two
  would have fought over certbot's lock file.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 10,
    unique: [
      period: 21_600,
      states: [:available, :scheduled, :retryable, :executing]
    ]

  alias OpsCenter.Domain.CertificateStatus
  alias OpsCenter.Infrastructure.CertIssuer
  alias OpsCenter.Monitoring.TlsProbe

  require Ash.Query
  require Logger

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 5)

  @doc """
  B-36: enqueue issuance for one name, skipping names http-01 cannot validate
  (wildcards, `_` DNS helpers). Best-effort: a failed insert is logged.
  """
  @spec request(String.t(), String.t() | nil) :: :ok
  def request(domain, slug) when is_binary(domain) do
    if String.starts_with?(domain, ["*.", "_"]) or domain == "" do
      :ok
    else
      case %{domain: domain, project_slug: slug} |> new() |> Oban.insert() do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning("IssueCertificate: could not enqueue #{domain}: #{inspect(reason)}")
      end

      :ok
    end
  end

  # 2m30s, 10m, 22m30s, 40m, then the 1h cap — ~6h15m over 10 attempts.
  #
  # The coefficient is set by Let's Encrypt, not by taste: LE allows 5 FAILED
  # validations per account per hostname per hour. This curve puts 4 attempts in
  # the first hour; at 60 it put 6, which would have earned "too many failed
  # authorizations" on top of whatever the real failure was — a rate-limit error
  # masking the diagnosis, on a job whose whole purpose here is to report one.
  # Only a name that RESOLVES can fail that way; `dns_ready?/1` turns the
  # still-propagating case back before certbot, so those retries are free.
  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: min(attempt * attempt * 150, 3_600)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"domain" => domain, "project_slug" => slug}}) do
    if CertIssuer.valid_domain?(domain) do
      if CertIssuer.dns_ready?(domain) do
        issue_and_record(slug, domain)
      else
        record(slug, domain, prev_expiry(domain), nil, "dns_not_resolved")
        {:error, :dns_not_resolved}
      end
    else
      # A name that can never be issued for must not retry forever.
      record(slug, domain, nil, nil, "invalid_domain")
      {:cancel, :invalid_domain}
    end
  end

  defp issue_and_record(slug, domain) do
    case CertIssuer.issue(domain) do
      :ok ->
        record_fresh(slug, domain)
        :ok

      {:error, reason} ->
        record(slug, domain, prev_expiry(domain), nil, inspect(reason))
        {:error, reason}
    end
  end

  # Same contract as CertExpiryCheck: on success probe the live handshake for
  # the real not_after/issuer; on probe failure fall back to the previous known
  # expiry + an error row, so issuance success is never masked by a flaky probe.
  defp record_fresh(slug, domain) do
    case TlsProbe.check(domain) do
      {:ok, not_after, issuer} ->
        record(slug, domain, not_after, issuer, nil)

      {:error, probe_reason} ->
        record(slug, domain, prev_expiry(domain), nil, inspect(probe_reason))
    end
  end

  defp prev_expiry(domain) do
    case prev_row(domain) do
      %{not_after: not_after} -> not_after
      _ -> nil
    end
  end

  defp prev_row(domain) do
    CertificateStatus
    |> Ash.Query.filter(domain == ^domain)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, row} -> row
      _ -> nil
    end
  end

  defp record(slug, domain, not_after, issuer, error) do
    CertificateStatus.record(
      domain,
      %{
        not_after: not_after,
        issuer: issuer,
        project_slug: slug,
        checked_at: DateTime.utc_now(),
        error: error
      },
      authorize?: false
    )
  rescue
    e -> Logger.warning("IssueCertificate: failed to record #{domain}: #{Exception.message(e)}")
  end
end

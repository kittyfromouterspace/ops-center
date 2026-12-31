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
  B-36: enqueue issuance for one name, unless there is nothing for us to issue:

  - names http-01 cannot validate: wildcards, `_` DNS helpers, names with no
    dot, IP literals and reserved or private suffixes (`.internal`, `.local`,
    `.lan`, `.localhost`, `.test`, `.invalid`, `.example`). CertExpiryCheck also
    probes internal names, and would otherwise request one every 6 h;
  - names of internal-audience projects and of platform (`system`) projects,
    whose certificates the haproxy role issues from the inventory. A second
    request could start a second certbot lineage for the same name;
  - names whose latest check found a covering certificate valid for more than
    30 days (certbot renews at 30), so re-saving a project costs nothing.

  Best-effort: a failed insert is logged.
  """
  @spec request(String.t(), String.t() | nil) :: :ok
  def request(domain, slug) when is_binary(domain) do
    cond do
      not issuable_name?(domain) -> :ok
      skipped_project?(slug) -> :ok
      covered?(domain) -> :ok
      true -> enqueue(domain, slug)
    end
  end

  @reserved_suffixes ~w(.internal .local .lan .localhost .test .invalid .example)

  @doc """
  Suffixes that can never carry a public certificate (reserved or private
  names). One list: `TlsCertificateExpiring` judges no row for these either.
  """
  @spec reserved_suffixes() :: [String.t()]
  def reserved_suffixes, do: @reserved_suffixes

  @doc false
  def issuable_name?(domain) do
    name = String.downcase(domain)

    name != "" and String.contains?(name, ".") and
      not String.starts_with?(name, ["*.", "_"]) and
      not String.ends_with?(name, @reserved_suffixes) and
      not match?({:ok, _}, :inet.parse_address(String.to_charlist(name)))
  end

  defp skipped_project?(nil), do: false

  defp skipped_project?(slug) do
    case OpsCenter.Domain.Project
         |> Ash.Query.for_read(:by_slug, %{slug: slug})
         |> Ash.read_one(authorize?: false) do
      {:ok, %{system: true}} -> true
      {:ok, %{audience: :internal}} -> true
      _ -> false
    end
  end

  defp covered?(domain) do
    case prev_row(domain) do
      %{error: nil, not_after: %DateTime{} = not_after} ->
        DateTime.diff(not_after, DateTime.utc_now(), :second) > 30 * 86_400

      %{error: nil, not_after: %NaiveDateTime{} = not_after} ->
        NaiveDateTime.diff(not_after, NaiveDateTime.utc_now(), :second) > 30 * 86_400

      _ ->
        false
    end
  end

  defp enqueue(domain, slug) do
    case %{domain: domain, project_slug: slug} |> new() |> Oban.insert() do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("IssueCertificate: could not enqueue #{domain}: #{inspect(reason)}")
    end

    :ok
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

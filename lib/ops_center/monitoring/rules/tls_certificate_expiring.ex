defmodule OpsCenter.Monitoring.Rules.TlsCertificateExpiring do
  @moduledoc """
  B-828: a TLS certificate we serve is close to expiry, already expired, or has
  not been readable for long enough that we no longer know.

  Zero of the 57 rules covered this. Certificates are renewed by certbot on the
  compute hosts and pushed into the chat-vm VM by `chat-cert-sync.service` —
  a renewal mechanism and a distribution mechanism, with nothing verifying
  either. The failure is silent right up until every client fails at once, at a
  moment nobody chose.

  ## Thresholds

  Warn at 21 days, critical at 7. Certbot renews at 30 days remaining, so 21 is
  "renewal should already have happened and did not" rather than "renewal is
  due" — the alert means something is wrong, not that a clock is ticking. 7 days
  is the point where a human has to intervene manually rather than wait for the
  next automatic attempt.

  ## Three states, not two

  A domain that cannot be reached is NOT a domain with a healthy certificate,
  and reporting it as fine would recreate the exact blindness this closes. But
  one failed check is also not an emergency, so:

    * expiry known and near      -> warn/critical on days remaining
    * expiry unknown or stale    -> warn, once the last SUCCESSFUL read is older
                                    than `@stale_hours` (a few missed cycles, not
                                    one)
    * expiry known and distant   -> silent, even if the latest check errored,
                                    because we still know when it expires

  That last case matters: a blip while holding a cert valid for 60 more days is
  genuinely not worth waking anyone.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.CertificateStatus
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :converger, action: nil, note: "certbot renews at 30 days remaining; IssueCertificate issues new ones."}

  @warn_days 21
  @crit_days 7

  # The check runs every 6h, so this is several consecutive failures, not one.
  @stale_hours 26

  @impl true
  def runbook_path, do: "tls-certificate-expiring.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-08-14 00:00:00Z]

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "A certificate we serve is near expiry or unreadable. Check certbot on the " <>
      "compute hosts (`systemctl status certbot.timer`, `certbot certificates`) — " <>
      "renewal happens at 30 days remaining, so a warning at 21 means renewal " <>
      "already failed. For sidecar-served names (e.g. an XMPP VM with " <>
      "a cert-sync service) also check that sync: the host cert can renew " <>
      "correctly and still not reach the VM. Runbook: " <>
      "tls-certificate-expiring.md."
  end

  @impl true
  def evaluate do
    case safe_read(CertificateStatus) do
      {:ok, rows} -> findings_for(rows, DateTime.utc_now())
      _ -> []
    end
  end

  @doc """
  Pure decision core (public for testing). One finding per breaching domain.
  """
  @spec findings_for([map()], DateTime.t()) :: [Finding.t()]
  def findings_for(rows, now) do
    rows
    |> Enum.reject(&reserved_domain?/1)
    |> Enum.map(&verdict(&1, now))
    |> Enum.reject(&is_nil/1)
  end

  # RFC 2606 / RFC 6761 names can never carry a public certificate. 2026-10-12:
  # `gone.test` / `shared.test` (+ www.) reached a prod project's domains and
  # raised four "never read successfully" warnings for 4.5 h.
  #
  # B-100: the list is the one certificate issuing refuses
  # (`IssueCertificate.reserved_suffixes/0`), so `.internal` and `.lan` are
  # covered too: nothing can issue for them, so nothing can be done about a
  # finding for them.
  @doc false
  def reserved_domain?(%{domain: domain}) when is_binary(domain) do
    name = "." <> (domain |> String.trim_trailing(".") |> String.downcase())

    String.ends_with?(name, OpsCenter.Jobs.IssueCertificate.reserved_suffixes())
  end

  def reserved_domain?(_), do: false

  defp verdict(%{not_after: %DateTime{} = not_after} = row, now) do
    days = DateTime.diff(not_after, now, :second) / 86_400

    cond do
      days <= @crit_days -> finding(row, :critical, expiry_message(row, days))
      days <= @warn_days -> finding(row, :warning, expiry_message(row, days))
      # Expiry known and comfortably distant. Even if the last check errored we
      # still know when it expires, so there is nothing to say.
      true -> nil
    end
  end

  # Never successfully read. Only speak once it has been failing for a while —
  # a domain added moments ago has not been checked yet and is not a fault.
  defp verdict(%{not_after: nil} = row, now) do
    if stale?(row, now) do
      finding(
        row,
        :warning,
        "TLS certificate for #{row.domain} has never been read successfully " <>
          "(last attempt #{ago(row, now)}): #{row.error || "no error recorded"}. " <>
          "Expiry is UNKNOWN — this is not evidence the certificate is healthy." <>
          mismatch_note(row)
      )
    end
  end

  defp verdict(_row, _now), do: nil

  # B-36: a name served with another certificate (usually HAProxy's default,
  # because none was ever issued). Only public tenant names are requested
  # (IssueCertificate.request/2 skips platform, internal and reserved names).
  defp mismatch_note(%{error: error}) when is_binary(error) do
    if String.contains?(error, "name_mismatch"),
      do:
        " The name is served with another certificate. For a public tenant name a certificate " <>
          "is requested automatically; platform and internal names need the haproxy role or a fix by hand.",
      else: ""
  end

  defp mismatch_note(_row), do: ""

  defp expiry_message(row, days) do
    rounded = Float.round(days, 1)

    if days < 0 do
      "TLS certificate for #{row.domain} EXPIRED #{abs(rounded)} days ago " <>
        "(#{row.not_after}, issuer #{row.issuer || "unknown"}) — clients are failing now."
    else
      "TLS certificate for #{row.domain} expires in #{rounded} days " <>
        "(#{row.not_after}, issuer #{row.issuer || "unknown"}; warn #{@warn_days}d, " <>
        "critical #{@crit_days}d). Certbot renews at 30 days, so renewal has already failed."
    end
  end

  defp stale?(%{checked_at: %DateTime{} = at}, now), do: DateTime.diff(now, at, :hour) >= @stale_hours

  # Never checked at all — no attempt recorded, so nothing to judge yet.
  defp stale?(_row, _now), do: false

  defp ago(%{checked_at: %DateTime{} = at}, now), do: "#{DateTime.diff(now, at, :hour)}h ago"

  # (never-checked fallback removed: Elixir 1.20's type system proves every row
  # reaching ago/2 has a DateTime checked_at, so "never" was unreachable)

  defp finding(row, severity, message) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: row.domain,
      severity: severity,
      message: message,
      metadata: %{
        "domain" => row.domain,
        "not_after" => row.not_after && DateTime.to_iso8601(row.not_after),
        "issuer" => row.issuer,
        "project_slug" => row.project_slug,
        "checked_at" => row.checked_at && DateTime.to_iso8601(row.checked_at),
        "error" => row.error,
        "warn_days" => @warn_days,
        "crit_days" => @crit_days,
        "remediation_hint" => remediation_hint()
      }
    }
  end
end

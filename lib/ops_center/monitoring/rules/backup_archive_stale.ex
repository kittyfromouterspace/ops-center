defmodule OpsCenter.Monitoring.Rules.BackupArchiveStale do
  @moduledoc """
  B-840: **there is no recent archive at the OFFSITE end.**

  ## Why this exists next to `BackupStale`

  `BackupStale` (B-821) asks *did the dump succeed* — per database, reported by
  `db-backup` about itself. This asks the different question: *is there a recent
  archive at Tarsnap?* A dump that succeeds locally and then fails to upload
  leaves B-821 green and nothing recoverable offsite.

  The 2026-07-30 failure would have been caught by either, which is the argument
  for having both rather than for having one. They fail independently: B-821 goes
  blind if the reporting POST breaks, this one goes blind if the host stops
  scanning, and neither can mask the other.

  This is the `:external` kind of B-828's decision D2 — the second of its two
  rows, the first being TLS expiry.

  ## Three states, never two

  "I could not ask" must never render as "backups are fine", and must not erase
  what we already knew either:

    * **fresh** — newest archive inside the window: silent.
    * **stale** — a real, readable answer that is too old. The alarming case, and
      it names the host and the age.
    * **unknown** — the host reports no archive facts at all, or the scan could
      not reach Tarsnap and the retained answer has since aged out. A distinct
      message, because the response is different: fix the observer first.

  A host that has never reported archives is not accused — `server_name` must be
  declared as carrying archives (a `:external` `ManagedService` row) before its
  silence counts. Absence of a declaration is absence of an expectation; that is
  the whole point of the B-820 registry.

  ## No I/O in `evaluate/0`

  Listing archives is a ~7 s network round trip (measured: 19 archives on
  the db voter). It runs hourly on the host as `tarsnap-archive-scan` and is shipped
  as a cached fact in the host-facts payload. Putting it in a rule that ticks
  every minute is exactly the shape B-447 exists to bound.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Backup integrity is a human judgement."}

  # The backup runs nightly. 36h gives a full missed run plus slack, without
  # letting two consecutive failures pass unseen. Same window as `BackupStale`
  # on purpose — the two answer different questions about the same nightly job,
  # and disagreeing about "how late is late" would only cost a triage cycle.
  @max_age_seconds 36 * 3600

  # A scan that cannot reach Tarsnap is not news on its own — the retained answer
  # is still good. It becomes news when we have been unable to refresh it long
  # enough that we could no longer tell a fresh archive from a missing one.
  @max_scan_gap_seconds 6 * 3600

  @impl true
  def runbook_path, do: "backup-archive-stale.md"

  @impl true
  def route, do: :notify

  # Ships in shadow: the fact has to reach production before the rule can be
  # trusted, and until the Ansible role runs on the db voter every declared host reads
  # as "never reported" — which is true, and would be a lot of noise about the
  # rollout rather than about the backups.
  @impl true
  def shadow_until, do: ~U[2026-08-07 00:00:00Z]

  @impl true
  def remediation_hint do
    "No recent Tarsnap archive for a host that is declared to hold them. Check " <>
      "`systemctl status db-backup tarsnap-archive-scan` on that host and list the " <>
      "archives directly: tarsnap --keyfile /etc/tarsnap/tarsnap.key --cachedir " <>
      "/var/cache/tarsnap --list-archives -v | sort -k2 | tail. Runbook: " <>
      "backup-archive-stale.md."
  end

  @impl true
  def evaluate do
    with {:ok, hosts} <- declared_archive_hosts(),
         {:ok, facts} <- safe_read(HostFact) do
      by_name = Map.new(facts, &{&1.server_name, &1})

      Enum.flat_map(hosts, fn host -> findings_for(host, Map.get(by_name, host)) end)
    else
      _ -> []
    end
  end

  @doc """
  Pure decision core for one declared host and its latest `HostFact` (or `nil`).
  `evaluate/0` is the DB-reading shell around this. Public for testing.
  """
  def findings_for(host, fact, now \\ DateTime.utc_now())

  # Declared to hold archives, but the control plane has never heard from it.
  def findings_for(host, nil, _now) do
    [unknown(host, "has never reported host facts, so its offsite archives are unverified")]
  end

  def findings_for(host, fact, now) do
    age = fact.newest_archive_at && DateTime.diff(now, fact.newest_archive_at, :second)
    scan_gap = fact.collected_at && DateTime.diff(now, fact.collected_at, :second)

    cond do
      # A readable, empty archive set. The worst case, and it must not hide
      # behind the least-urgent state.
      is_nil(age) and empty_archive_set?(fact) ->
        [stale(host, fact, nil, "has NO offsite archives at all")]

      # Never scanned, or the timestamp was unreadable.
      is_nil(age) ->
        [unknown(host, "reports no readable archive timestamp#{because(fact)}")]

      age > @max_age_seconds and is_binary(fact.archives_error) ->
        [
          stale(
            host,
            fact,
            age,
            "newest offsite archive is #{hours(age)}h old AND the archive list " <>
              "cannot be read (#{truncate(fact.archives_error)}) — it may be older still"
          )
        ]

      age > @max_age_seconds ->
        [stale(host, fact, age, "newest offsite archive is #{hours(age)}h old")]

      # The answer is comfortably fresh. A failed scan on top of that is a blip,
      # not an alert — the same asymmetry `TlsCertificateExpiring` uses. It only
      # becomes news once we have been unable to refresh for long enough that the
      # retained answer could be hiding a gap.
      is_binary(fact.archives_error) and stale_scan?(scan_gap) ->
        [
          unknown(
            host,
            "archive list has been unreadable for #{hours(scan_gap)}h " <>
              "(#{truncate(fact.archives_error)}) — the newest known archive is " <>
              "#{hours(age)}h old and may no longer be the newest"
          )
        ]

      true ->
        []
    end
  end

  # `count: 0` from a scan that SUCCEEDED. Distinct from a nil count, which means
  # the scan failed and reported nothing.
  defp empty_archive_set?(fact), do: Map.get(fact.archives || %{}, "count") == 0

  defp stale_scan?(nil), do: true
  defp stale_scan?(gap), do: gap > @max_scan_gap_seconds

  defp because(%{archives_error: e}) when is_binary(e), do: " (#{truncate(e)})"
  defp because(_), do: ""

  defp stale(host, fact, age, phrase) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: host,
      severity: :critical,
      message: "Offsite backup stale: #{host} #{phrase}",
      metadata: base_metadata(host, fact, age)
    }
  end

  defp unknown(host, phrase) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: host,
      severity: :warning,
      message: "Offsite backup UNKNOWN: #{host} #{phrase}",
      metadata: Map.put(base_metadata(host, nil, nil), "state", "unknown")
    }
  end

  defp base_metadata(host, fact, age) do
    %{
      "host" => host,
      "newest_archive_name" => fact && fact.newest_archive_name,
      "newest_archive_at" => fact && fact.newest_archive_at && DateTime.to_iso8601(fact.newest_archive_at),
      "age_seconds" => age,
      "max_age_seconds" => @max_age_seconds,
      "archives_error" => fact && fact.archives_error
    }
  end

  # The registry is the declaration (§1.1): a host is expected to hold archives
  # because a row says so, not because this rule hardcodes a hostname. Adding a
  # second backup host is then a seed change, not a code change.
  defp declared_archive_hosts do
    ManagedService
    |> Ash.Query.filter(kind == :external and enabled == true)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, rows} ->
        {:ok,
         rows
         |> Enum.filter(&archive_row?/1)
         |> Enum.flat_map(& &1.hosts)
         |> Enum.uniq()}

      _ ->
        :error
    end
  end

  defp archive_row?(row), do: Map.get(row.liveness || %{}, "probe") == "tarsnap_archive_age"

  defp truncate(s) when is_binary(s) and byte_size(s) > 160, do: binary_part(s, 0, 160) <> "…"

  defp truncate(s), do: s

  defp hours(nil), do: "?"
  defp hours(seconds), do: Float.round(seconds / 3600, 1)
end

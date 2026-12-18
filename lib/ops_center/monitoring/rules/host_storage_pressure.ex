defmodule OpsCenter.Monitoring.Rules.HostStoragePressure do
  @moduledoc """
  Per-host storage pressure from the B-434 `host_facts` feed — the failure
  classes the aggregate rootfs `host_disk_pct` (DiskHigh) cannot see:

    * **meili dataset full** — `meili_mount_pct` high (the 2026-06-29 a build host
      meili at 98% while the pool showed 82%).
    * **pool full** — `worst_pool_cap_pct` high across any zpool.
    * **ZFS snapshot bloat** — `meili_usedbysnapshots_bytes` over budget (the
      215 GB transport-snapshot leak that was invisible to the heartbeat).
    * **any reported mount filling** — every entry in `mounts`, which is the
      only disk signal a non-Firecracker host has at all (B-822).

  Notify tier, not page: these give lead time (meili degrades but the app stays
  up; a snapshot leak fills slowly) — the point is to surface them from a query /
  the daily sweep BEFORE they become a DiskHigh page, which is exactly what the
  manual sweep had to SSH for. Scope is per-server (`scope_key` = server name);
  only fresh `host_facts` rows count, so a host that stopped posting can't fire a
  stale alert.

  ## Why the generic `mounts` scan exists (B-822)

  Every other breach above is ZFS- or Meili-shaped, so on a host with neither
  this rule had nothing to say. **the db voter is exactly that host** — a `db_voters`
  box with a PG replica, one of three raft votes, and every offsite Tarsnap
  archive. It runs no ZFS (`pools: []`, `worst_pool_cap_pct: nil`) and no Meili
  (`meili_mount_pct: nil`), so `finding_for/1` returned `[]` for it
  unconditionally.

  And it is invisible to `DiskHigh` too, for an unrelated reason: that rule reads
  `Metric` rows, which are written by the **fusebox** bare-metal heartbeat
  (B-170). A host with no fusebox posts no metrics — verified 2026-08-01, the
  last hour of `:disk` metrics covers several hosts and nothing else.

  So the fleet's backup host could fill with no rule able to notice, which is
  the hazard B-822 was filed on. Its reporter (`host_facts_reporter`) already
  ships the mount — `/` at 61% and climbing ~2.5 pp/day — and nothing read it.
  Producer shipped, consumer never existed, the same shape as B-833 item 3.

  The scan is deliberately generic rather than the db voter-specific: any host that
  reports a mount gets it watched, so the next non-Firecracker host needs no
  change here. The Meili mount is excluded because it already has a dedicated
  breach with its own (earlier) thresholds — counting it twice would double-report
  the same filesystem.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :converger, action: nil, note: "Convergers.HostStorage GCs stale meili transport snapshots."}

  # Pump posts every 60s; ignore rows older than this (host stopped reporting).
  @stale_threshold_seconds 300

  @meili_mount_warn 90
  @meili_mount_crit 97
  @pool_cap_warn 90
  @pool_cap_crit 95
  # A single kept transport base is ~50 GB (healthy); a leak accumulates
  # multiples (the incident was 215 GB). Flag well above one base.
  @snapshot_bloat_bytes 150 * 1024 * 1024 * 1024
  # ...but only where it COSTS something. Snapshot bytes are not themselves a
  # fault: a build box legitimately holds several bases as its rollback budget,
  # and on a roomy pool that is the system working. Gating on capacity turns
  # "there are a lot of snapshots" into "there are a lot of snapshots AND the
  # pool is filling", which is the only version an operator can act on.
  #
  # Measured 2026-07-31: a build host held 165 GiB of bases at 43% cap with 638 GB
  # free and alerted anyway — a warning about a host in no danger, re-notified
  # hourly. The same absolute threshold would stay SILENT on a small host at
  # 95%. Both errors come from measuring bytes without headroom.
  @snapshot_bloat_min_cap_pct 60

  # Generic mounts. Same numbers as `pool_full` — it is the same concern (a
  # filesystem filling) measured one layer up — and deliberately NOT the earlier
  # meili thresholds, which are early because Meili degrades before the disk is
  # actually full. At the db voter's observed ~2.5 pp/day this gives roughly a
  # fortnight of notice from today's 61%.
  @mount_warn 90
  @mount_crit 95
  # Already covered, with its own thresholds, by the meili_full breach.
  @meili_mount_path "/var/lib/meilisearch"

  @impl true
  def runbook_path, do: "host-storage-pressure.md"

  @impl true
  def route, do: :notify

  # Ships in shadow (dashboard-only) for a week to confirm zero false alarms on
  # the brand-new host_facts feed before it notifies. (Current fleet is well
  # under every threshold, so it should be quiet from day one.)
  @impl true
  def shadow_until, do: ~U[2026-07-06 00:00:00Z]

  @impl true
  def slo_id, do: "F"

  @impl true
  def remediation_hint do
    "meili-full: GC stale ZFS transport snapshots (zfs list -t snapshot on the host; " <>
      "no-clone snapshots are reclaimable) or grow the dataset. pool-full: check golden-zvol / " <>
      "snapshot reservation (B-204). snapshot-bloat on the BUILD box: do NOT start by destroying " <>
      "bases — the builder cannot prune a base a RECEIVER is still pinned on, so bloat here is " <>
      "usually a symptom of a stuck receiver, not a builder fault. Check `meili_ship_lag` / " <>
      "`meili_ship_failing` and `index_state` for a serving host whose received_hwm is far behind " <>
      "first; unwedge that host and the builder prunes itself on the next cycle (proven 2026-07-31: " <>
      "165 -> 64 GiB with no manual destroy). Destroying a pinned base breaks the incremental chain " <>
      "and forces a full reseed. mount-full: a reported filesystem is filling. On a host with no " <>
      "ZFS and no Meili (a db_voter such as server3) this is the ONLY disk signal that exists — " <>
      "DiskHigh reads Metric rows written by the fusebox heartbeat and a host without fusebox posts " <>
      "none, so do not wait for it to page. On server3 that filesystem also holds every offsite " <>
      "Tarsnap archive: check /var/backups and db-backup retention before growing the disk. " <>
      "Query `host_facts` for detail."
  end

  @impl true
  def evaluate do
    case safe_read(HostFact) do
      {:ok, rows} ->
        rows
        |> Enum.filter(&fresh?/1)
        |> Enum.flat_map(&finding_for/1)

      _ ->
        []
    end
  end

  defp fresh?(%{collected_at: %DateTime{} = ts}),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) < @stale_threshold_seconds

  defp fresh?(_), do: false

  @doc """
  Pure per-host decision core: given a host-facts row (or a map with the same
  scalar keys), return the findings for any breached threshold. `evaluate/0` is
  the DB-reading + freshness-filtering shell around this. Public for testing.
  """
  def finding_for(hf) do
    case breaches(hf) do
      [] ->
        []

      breaches ->
        severity =
          if Enum.any?(breaches, &(&1.severity == :critical)), do: :critical, else: :warning

        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: hf.server_name,
            severity: severity,
            message: "#{hf.server_name} storage pressure: #{Enum.map_join(breaches, "; ", & &1.detail)}",
            metadata: %{
              "server" => hf.server_name,
              "worst_pool_cap_pct" => hf.worst_pool_cap_pct,
              "meili_mount_pct" => hf.meili_mount_pct,
              "meili_usedbysnapshots_bytes" => hf.meili_usedbysnapshots_bytes,
              "meili_snapshot_count" => hf.meili_snapshot_count,
              "breaches" => Enum.map(breaches, & &1.kind),
              "collected_at" => hf.collected_at && DateTime.to_iso8601(hf.collected_at)
            }
          }
        ]
    end
  end

  # Each breached condition → %{kind, severity, detail}.
  defp breaches(hf) do
    []
    |> add_pct(hf.meili_mount_pct, @meili_mount_warn, @meili_mount_crit, "meili_full", fn pct, sev ->
      "meili mount #{pct}% (#{sev})"
    end)
    |> add_pct(hf.worst_pool_cap_pct, @pool_cap_warn, @pool_cap_crit, "pool_full", fn pct, sev ->
      "worst pool #{pct}% (#{sev})"
    end)
    |> add_snapshot(
      hf.meili_usedbysnapshots_bytes,
      hf.meili_snapshot_count,
      hf.worst_pool_cap_pct
    )
    |> add_mounts(Map.get(hf, :mounts))
  end

  # One breach per over-threshold mount. On a ZFS host this is usually silent
  # (rootfs sits at 1-3%); on a host with no pools and no Meili it is the ONLY
  # storage signal there is — see the moduledoc on the db voter.
  defp add_mounts(acc, mounts) when is_list(mounts) do
    Enum.reduce(mounts, acc, fn m, inner ->
      path = m["mount"] || m[:mount]
      pct = m["pct"] || m[:pct]

      if path == @meili_mount_path do
        inner
      else
        add_pct(inner, pct, @mount_warn, @mount_crit, "mount_full", fn p, sev ->
          "mount #{path} #{p}% (#{sev})"
        end)
      end
    end)
  end

  defp add_mounts(acc, _mounts), do: acc

  defp add_pct(acc, pct, warn, crit, kind, detail_fn) when is_integer(pct) do
    cond do
      pct >= crit ->
        [%{kind: kind, severity: :critical, detail: detail_fn.(pct, "critical")} | acc]

      pct >= warn ->
        [%{kind: kind, severity: :warning, detail: detail_fn.(pct, "warning")} | acc]

      true ->
        acc
    end
  end

  defp add_pct(acc, _pct, _warn, _crit, _kind, _detail_fn), do: acc

  defp add_snapshot(acc, bytes, count, cap_pct)
       when is_integer(bytes) and bytes >= @snapshot_bloat_bytes and is_integer(cap_pct) and
              cap_pct >= @snapshot_bloat_min_cap_pct do
    gib = Float.round(bytes / (1024 * 1024 * 1024), 1)

    [
      %{
        kind: "snapshot_bloat",
        severity: :warning,
        detail:
          "meili snapshots #{gib} GiB across #{count || "?"} with the pool at #{cap_pct}% " <>
            "(a RECEIVER may be stuck — see below)"
      }
      | acc
    ]
  end

  defp add_snapshot(acc, _bytes, _count, _cap_pct), do: acc
end

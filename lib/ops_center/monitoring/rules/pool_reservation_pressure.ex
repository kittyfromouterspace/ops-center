defmodule OpsCenter.Monitoring.Rules.PoolReservationPressure do
  @moduledoc """
  B-220 (B-204 residual): **ZFS pool reservation exhaustion** — the host-ENOSPC
  precursor a plain disk-usage alert cannot see.

  ## Why this exists

  Each B-187 golden zvol carries a full `refreservation`, so the pool's
  *available* space (post-reservation) can hit zero while `zpool` capacity still
  reports free bytes. That is exactly the 2026-06-15 / 2026-06-22 a compute host
  failures: host `/` at 100% / ENOSPC while `zpool list` FREE was non-trivial —
  invisible to `DiskHigh` (which reads `host_disk_pct`, a usage ratio, not the
  reservation-adjusted `available`).

  Fusebox already reaps clone-less goldens + orphaned instance clones
  (`Fusebox.Cleanup` → `Zfs.gc_goldens`, B-204/B-336) and emits a
  `[:fusebox, :zfs, :pool_pressure]` telemetry signal — but that signal is
  host-local. Until ops_center pages on it, a reservation blow-up is silent on
  `/drift` (manifest §1.6 — visibility before action). This rule is the
  consumer: it reads `Fusebox.Zfs.pool_pressure/0` per host each tick over the
  same RPC channel `MeilisearchMemoryHigh` uses.

  ## Thresholds

  `available_bytes` is the reservation-adjusted free space (lower = worse —
  inverted from `MeilisearchMemoryHigh`):

  - `:warning` below #{10} GiB — matches fusebox's own `check_pool_pressure`
    log threshold; act soon (GC stale goldens — see runbook).
  - `:critical` below #{3} GiB — host ENOSPC is imminent; act now.

  ## :unknown stays quiet

  RPC failure or `:error` (fusebox down / mid-restart / non-ZFS host) emits
  nothing — `FuseboxPeerUnreachable` owns that failure mode. A non-ZFS host
  (`pool_pressure/0` → `:error`) is simply out of scope for this rule.

  ## Scope

  Per-host. One finding per server, `scope_key` is the server name.
  Cross-project — evaluated by `MonitoringTick` on the 1-minute cadence.
  Ships in shadow until 2026-06-29, then `:notify`.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Capacity."}

  @gib 1024 * 1024 * 1024

  # B-220 §thresholds: warn matches fusebox's @pool_available_warn_bytes (10 GiB).
  @warning_bytes 10 * @gib
  @critical_bytes 3 * @gib

  @rpc_timeout_ms 5_000

  @shadow_until ~U[2026-06-29 00:00:00Z]

  @impl true
  def runbook_path, do: "pool-reservation-pressure.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: @shadow_until

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "ZFS pool available space (post-refreservation) is low — host ENOSPC is the " <>
      "next step even though `zpool` may still show free bytes. GC clone-less " <>
      "golden zvols (the B-204 recovery) and check for orphaned instance clones. " <>
      "See runbook pool-reservation-pressure.md."
  end

  @impl true
  def evaluate do
    FirecrackerManager.configured_servers()
    |> Enum.map(fn server -> {server, available_bytes(server)} end)
    |> Enum.flat_map(fn {server, avail} -> finding(server, avail) end)
  rescue
    e ->
      Logger.warning("PoolReservationPressure.evaluate failed: #{Exception.message(e)}")
      []
  end

  @doc """
  Pure decision core: server + `{:ok, available_bytes}` (or `:unknown`) → at most
  one finding. Split from `evaluate/0` so it is unit-testable without a cluster.

  `:unknown` (RPC failed, or a non-ZFS host) emits nothing — unreachable fusebox
  is `FuseboxPeerUnreachable`'s job.
  """
  @spec finding(String.t(), {:ok, non_neg_integer()} | :unknown) :: [Finding.t()]
  def finding(_server, :unknown), do: []

  def finding(server, {:ok, avail}) when avail < @warning_bytes do
    severity = if avail < @critical_bytes, do: :critical, else: :warning
    gib = Float.round(avail / @gib, 1)

    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: server,
        severity: severity,
        message:
          "ZFS pool reservation pressure on #{server}: #{gib} GiB available " <>
            "(warning < 10 GiB, critical < 3 GiB) — reservation exhaustion is the " <>
            "host-ENOSPC precursor `DiskHigh` can't see; GC stale goldens. " <>
            "See pool-reservation-pressure.md",
        metadata: %{
          "server" => server,
          "available_bytes" => avail,
          "warning_bytes" => @warning_bytes,
          "critical_bytes" => @critical_bytes
        }
      }
    ]
  end

  def finding(_server, {:ok, _avail}), do: []

  # Read reservation-adjusted available bytes from the host via Fusebox RPC.
  # `Fusebox.Zfs.pool_pressure/0` returns {:ok, %{pool, available_bytes}} | :error.
  @spec available_bytes(String.t()) :: {:ok, non_neg_integer()} | :unknown
  defp available_bytes(server) do
    node = FirecrackerManager.fusebox_node(server)
    FirecrackerManager.ensure_fusebox_cookie(node)

    case :rpc.call(node, Fusebox.Zfs, :pool_pressure, [], @rpc_timeout_ms) do
      {:ok, %{available_bytes: avail}} when is_integer(avail) and avail >= 0 -> {:ok, avail}
      _badrpc_or_error -> :unknown
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end
end

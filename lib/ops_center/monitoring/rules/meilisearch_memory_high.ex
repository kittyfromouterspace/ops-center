defmodule OpsCenter.Monitoring.Rules.MeilisearchMemoryHigh do
  @moduledoc """
  **A Meilisearch host is running low on *available* memory** — warn before the
  kernel OOM-killer picks a victim, not after.

  ## Why this measures host availability, not Meili RSS (2026-06-23 rewrite)

  Meilisearch runs as a Podman container on bare metal, outside the VM resource
  tracking. The original rule alerted on absolute `meilisearch` process RSS
  (≥20/≥40 GiB). That signal is **wrong for an OOM precursor**: the bulk of
  Meili's RSS is its mmapped LMDB index — *reclaimable page-cache*, which the
  kernel drops under pressure and which `MemAvailable` already counts as free. On
  the dedicated search host (a build host) the index legitimately caches ~36–40 GiB,
  so the RSS rule fired a permanent false `:critical` while the host had 36 GiB
  genuinely available. Worse, once the Meili cgroup `MemoryHigh`/`MemoryMax`
  ceilings landed (meilisearch role, same day), RSS is pinned near `MemoryHigh` by
  design — so an absolute-RSS rule would false-fire on every search host forever.

  The real OOM risk is **anonymous** memory (Meili indexing bursts =
  `MEILI_MAX_INDEXING_MEMORY`, co-tenant Firecracker build VMs) filling RAM with
  non-reclaimable pages. That shows up as falling `MemAvailable`, regardless of
  how much evictable cache Meili holds. So the rule now triggers on the host's
  available-memory *fraction* — role-agnostic, cap-aware, and true to manifest
  §1.6 (the signal must reflect reality, not an artifact). Meili RSS + the host
  total are carried in the message/metadata for actionability.

  Pairs with: the Meili cgroup ceilings (which keep Meili from *causing* host OOM
  by reclaiming its own cache first) and zram swap (anonymous-spike relief), both
  in the Ansible roles. This rule is the catch when anon pressure builds anyway.

  ## Detection

  Per host, one Fusebox RPC reads `/proc/meminfo` (`MemAvailable`, `MemTotal`)
  plus the summed `meilisearch` RSS for context.

  ## Thresholds

  - `:warning` when `MemAvailable` < 12% of `MemTotal` (~7.4 GiB on a 62 GiB host).
  - `:critical` when `MemAvailable` < 6% (~3.7 GiB) — anon has nearly filled RAM
    and reclaimable cache is exhausted; act now (lower `MEILI_MAX_INDEXING_MEMORY`,
    cap `MEILI_MAX_INDEXING_THREADS`, shed a co-tenant VM, or add RAM / a host).

  ## :unknown stays quiet

  RPC failure (fusebox down/mid-restart) emits nothing — `FuseboxPeerUnreachable`
  owns that. A host not running Meili (RSS 0) is skipped: this rule scopes to
  Meili hosts, and a down container is `HAProxyDown`'s job, not a memory rule's.

  ## Scope

  Per-host. One finding per server, `scope_key` is the server name. Cross-project,
  `MonitoringTick` 1-minute cadence.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Capacity."}

  @gib 1024 * 1024 * 1024

  # OOM-precursor thresholds as a fraction of host RAM (role-agnostic).
  @warning_frac 0.12
  @critical_frac 0.06

  @rpc_timeout_ms 5_000

  # Memory PSI (`/proc/pressure/memory`, `some avg60`, in %): the share of the
  # last minute in which some task stalled waiting for memory. Low
  # `MemAvailable` alone is not pressure on a Firecracker host: guest RAM the
  # VM has touched counts as used on the host for good. a build host, 2026-10-21:
  # the 52 GiB example_app compute VM left ~3 GiB available (under the critical
  # fraction) with PSI at 0.00 and swap unused, and the alert sat open.
  # Below this floor nothing is waiting, so nothing fires. An unreadable PSI
  # (older kernel, parse failure) falls back to the fraction alone.
  @psi_floor 1.0

  @impl true
  def runbook_path, do: "meilisearch.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "A Meilisearch host is low on available memory (anonymous pressure, not " <>
      "evictable index cache). Lower MEILI_MAX_INDEXING_MEMORY or " <>
      "MEILI_MAX_INDEXING_THREADS (meilisearch Ansible role), shed a co-tenant " <>
      "VM, or add RAM / a dedicated search host. The Meili cgroup MemoryHigh/Max " <>
      "ceilings + zram cushion this; a sustained fire means anon genuinely " <>
      "outgrew RAM. See runbook meilisearch.md §Memory pressure."
  end

  @impl true
  def evaluate do
    FirecrackerManager.configured_servers()
    |> Enum.map(fn server -> {server, mem_stats(server)} end)
    |> Enum.flat_map(fn {server, stats} -> finding(server, stats) end)
  rescue
    e ->
      Logger.warning("MeilisearchMemoryHigh.evaluate failed: #{Exception.message(e)}")
      []
  end

  @doc """
  Pure decision core: server + `{:ok, %{available, total, meili_rss}}` (or
  `:unknown`) → at most one finding. Split from `evaluate/0` so it is
  unit-testable without a cluster.

  `:unknown` (RPC failure) and a host not running Meili (`meili_rss == 0`) emit
  nothing.
  """
  @spec finding(String.t(), {:ok, map()} | :unknown) :: [Finding.t()]
  def finding(_server, :unknown), do: []
  def finding(_server, {:ok, %{meili_rss: 0}}), do: []
  def finding(_server, {:ok, %{total: total}}) when not (total > 0), do: []

  def finding(_server, {:ok, %{psi_some_avg60: psi}}) when is_number(psi) and psi < @psi_floor, do: []

  def finding(server, {:ok, %{available: available, total: total, meili_rss: meili_rss} = stats}) do
    frac = available / total
    psi = Map.get(stats, :psi_some_avg60)

    cond do
      frac < @critical_frac -> [build(server, :critical, available, total, meili_rss, psi)]
      frac < @warning_frac -> [build(server, :warning, available, total, meili_rss, psi)]
      true -> []
    end
  end

  defp build(server, severity, available, total, meili_rss, psi) do
    avail_gib = Float.round(available / @gib, 1)
    total_gib = Float.round(total / @gib, 1)
    meili_gib = Float.round(meili_rss / @gib, 1)

    %Finding{
      rule_module: __MODULE__,
      scope_key: server,
      severity: severity,
      message:
        "#{server} low on memory: #{avail_gib} GiB available of #{total_gib} GiB " <>
          "(warn < 12%, critical < 6%) — " <>
          consumer_clause(available, total, meili_rss, meili_gib) <>
          "; see meilisearch.md §Memory pressure",
      metadata: %{
        "server" => server,
        "mem_available_bytes" => available,
        "mem_total_bytes" => total,
        "meili_rss_bytes" => meili_rss,
        "psi_some_avg60" => psi,
        "psi_floor" => @psi_floor,
        "warning_frac" => @warning_frac,
        "critical_frac" => @critical_frac
      }
    }
  end

  # 2026-10-21 a build host: 4.0 of 62.6 GiB available with Meili at 0.0 GiB, and the
  # message pointed the reader at Meili's index cache. When Meili holds under a
  # tenth of what is in use, the memory went to VMs or other processes, so say so.
  @doc false
  def consumer_clause(available, total, meili_rss, meili_gib) do
    if meili_rss * 10 < total - available do
      "Meili holds only #{meili_gib} GiB, so the pressure is from VMs or other " <>
        "host processes: check `fusebox-ctl list` memory and shed or resize a co-tenant VM"
    else
      "Meili RSS #{meili_gib} GiB (mostly evictable index cache)"
    end
  end

  # One RPC: host MemAvailable/MemTotal (KiB) + summed meilisearch RSS (KiB).
  @spec mem_stats(String.t()) :: {:ok, map()} | :unknown
  defp mem_stats(server) do
    node = FirecrackerManager.fusebox_node(server)
    FirecrackerManager.ensure_fusebox_cookie(node)

    cmd =
      "awk '/^MemAvailable:/{a=$2} /^MemTotal:/{t=$2} END{print a\" \"t}' /proc/meminfo; " <>
        "ps -o rss= -C meilisearch | awk '{s+=$1} END{print s+0}'; " <>
        "awk '/^some/{split($3,a,\"=\"); print a[2]}' /proc/pressure/memory 2>/dev/null"

    case :rpc.call(
           node,
           System,
           :cmd,
           ["sh", ["-c", cmd], [stderr_to_stdout: true]],
           @rpc_timeout_ms
         ) do
      {output, 0} -> parse_mem(output)
      _badrpc_or_error -> :unknown
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  # Expects "<avail_kib> <total_kib>", then "<meili_rss_kib>", then optionally
  # the memory PSI `some avg60` percentage.
  @doc false
  def parse_mem(output) do
    case output |> String.split("\n", trim: true) |> Enum.map(&String.trim/1) do
      [mem_line, rss_line | rest] ->
        with [a, t] <- String.split(mem_line, " ", trim: true),
             {avail_kib, _} <- Integer.parse(a),
             {total_kib, _} <- Integer.parse(t),
             {rss_kib, _} <- Integer.parse(rss_line) do
          {:ok,
           %{
             available: avail_kib * 1024,
             total: total_kib * 1024,
             meili_rss: rss_kib * 1024,
             psi_some_avg60: parse_psi(rest)
           }}
        else
          _ -> :unknown
        end

      _ ->
        :unknown
    end
  end

  defp parse_psi([line | _]) do
    case Float.parse(line) do
      {psi, _} -> psi
      :error -> nil
    end
  end

  defp parse_psi(_), do: nil
end

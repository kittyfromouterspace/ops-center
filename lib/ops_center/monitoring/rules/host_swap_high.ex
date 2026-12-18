defmodule OpsCenter.Monitoring.Rules.HostSwapHigh do
  @moduledoc """
  **Swap under active memory pressure on a host** (B-591).

  The 2026-07-14 SSH sweep found swap pinned ~99% on BOTH serving hosts
  (several hosts) with no MCP tool surfacing it — a thin-memory-headroom
  condition invisible to `DiskHigh`, `VmMemoryPressure`, and the dashboards.
  B-591 added `host_swap_pct` to the fusebox bare-metal heartbeat; this rule
  turns it into a signal.

  ## Swap here is zram. Occupancy is a design property, not a symptom.

  The `:swap` metric is *occupancy* — how full swap is — NOT swap **I/O**. On
  these hosts swap is a **zram** device: compressed pages held in RAM, sized
  ram/4. Linux parks idle anonymous pages in it and leaves them there, so it
  saturates over uptime **by design**, and a full zram is RAM being *saved*, not
  headroom being lost. Measured on a compute host, 2026-08-10: 7.8 GiB of pages
  compressed to 3.0 GiB (2.6x) — a ~4.8 GiB saving, at 99.98% "swap used", with
  20/63 GiB MemAvailable, memory PSI 0.01 and zero OOM kills in 58 days.

  ## The `:climbing` arm is gone (B-1044)

  B-591 tried to rescue occupancy by gating on GROWTH: swap ≥ 90% plus a rise of
  ≥ 10pp over 15 min. That arm fired on **deploy churn** and asserted "active
  memory pressure" while the host was fine. Both 2026-08-10 firings prove it:

  | host | fired | what was happening | host RAM |
  |---|---|---|---|
  | a compute host | 08:57, +10.2pp | fusebox deploy — new VMs booting | 65.0% |
  | a compute host | 10:07, +14.0pp | ops_center deploy — new VMs booting | 64.2% |

  Both self-resolved in 1–2 min. A swap starts, new VMs boot, zram absorbs their
  cold pages, occupancy climbs. That is zram working. It is not pressure, and
  saying "active memory pressure" in the message taught every reader — human and
  agent — to re-derive the same wrong conclusion, repeatedly.

  So the growth arm is REMOVED rather than retuned. There is no percentage-point
  threshold that distinguishes "deploy" from "trouble", because the distinguishing
  fact is not in the swap series at all.

  ## What remains, and what replaced it

  One arm: swap ≥ #{90.0}% **AND** host RAM ≥ #{90.0}%. Both exhausted at once is
  genuinely pre-OOM and cannot be explained by parked idle pages.

  The real memory signal now lives elsewhere, where it belongs:

    * `VmOomKilled` (B-1044) — a process was ACTUALLY OOM-killed. Pages.
    * `VmMemoryPressure` (B-150) — PSI stall, the "is this VM starved" signal.

  ## Scope

  Per-server. `scope_key` is the server name. `:notify` / `:warning`, never a
  page: even a genuinely tight host is a headroom warning, and the thing that
  deserves waking someone is an OOM, which now has its own rule.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Metric
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  require Ash.Query
  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Capacity."}

  # Occupancy floor: below this, swap is never a concern.
  @swap_threshold 90.0
  # Host RAM this full means swap is maxed AND there's no RAM headroom — the one
  # combination parked zram cannot explain.
  @mem_threshold 90.0
  @stale_threshold_seconds 300

  @impl true
  def runbook_path, do: "host-swap-high.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "F"

  # Ship in shadow for a validation week: several hosts are already ~99%, so this
  # would notify on both immediately. Shadow logs the findings without paging
  # while we confirm 90% is the right line and it isn't pure creep-noise.
  @impl true
  def shadow_until, do: ~U[2026-07-22 00:00:00Z]

  @impl true
  def remediation_hint do
    "Swap AND host RAM are both ≥90% — the one combination parked zram cannot explain. " <>
      "Do NOT read swap occupancy on its own as pressure: these hosts run zram (compressed " <>
      "in-RAM, sized ram/4) and sit near-full by design, saving RAM rather than losing it. " <>
      "Find the hungry workload via per-VM cgroup + PSI (VmMemoryPressure), then cap it " <>
      "(Project.memory_mb / MEILI_MAX_INDEXING_MEMORY / queue concurrency) or add RAM. " <>
      "If something was actually killed, VmOomKilled fires separately and is the real " <>
      "incident. See host-swap-high.md."
  end

  @impl true
  def evaluate do
    stale_cutoff = DateTime.shift(DateTime.utc_now(), second: -@stale_threshold_seconds)

    with {:ok, servers} <- safe_read(Server),
         {:ok, swap_metrics} <- recent_metrics(:swap, stale_cutoff, host_only?: false),
         {:ok, mem_metrics} <- recent_metrics(:memory, stale_cutoff, host_only?: true) do
      server_by_id = Map.new(servers, &{&1.id, &1})
      mem_by_server = latest_value_by_server(mem_metrics)
      findings_from(swap_metrics, mem_by_server, server_by_id)
    else
      _ -> []
    end
  end

  @doc """
  Pure core: per server, fire only when swap is over the occupancy floor AND the
  host's RAM is also near-full. Public for tests.

  `swap_metrics` is the recent list of `:swap` rows; `mem_by_server` maps a
  server_id to its latest host `host_mem_pct`; `server_by_id` resolves names.
  """
  @spec findings_from([map()], %{optional(term()) => number()}, %{optional(term()) => struct()}) ::
          [Finding.t()]
  def findings_from(swap_metrics, mem_by_server, server_by_id) do
    swap_metrics
    |> Enum.group_by(& &1.server_id)
    |> Enum.flat_map(fn {server_id, rows} ->
      evaluate_server(server_id, rows, Map.get(mem_by_server, server_id), server_by_id)
    end)
  end

  # No swap samples → nothing to say.
  defp evaluate_server(_server_id, [], _mem, _server_by_id), do: []

  defp evaluate_server(server_id, rows, host_mem, server_by_id) do
    latest = Enum.max_by(rows, & &1.recorded_at, DateTime)

    if latest.value >= @swap_threshold and is_number(host_mem) and host_mem >= @mem_threshold do
      build_finding(server_id, latest, server_by_id, host_mem)
    else
      # Either below the floor, or full-but-RAM-has-headroom: parked zram. Benign.
      []
    end
  end

  # B-447: filter in the query — a full `safe_read(Metric)` pulls the whole
  # (multi-million-row) metrics table into the BEAM every tick. Host-charged
  # rows carry a `server_id` and no `vm_id` (manifest §1.4 / B-170); the
  # `host_only?` guard excludes per-VM guest-memory rows (B-052) that share the
  # `:memory` type.
  defp recent_metrics(type, cutoff, opts) do
    host_only? = Keyword.get(opts, :host_only?, false)

    query =
      if host_only? do
        Ash.Query.filter(Metric, metric_type == ^type and recorded_at > ^cutoff and is_nil(vm_id))
      else
        Ash.Query.filter(Metric, metric_type == ^type and recorded_at > ^cutoff)
      end

    Ash.read(query, authorize?: false)
  rescue
    e ->
      Logger.warning("#{__MODULE__}.recent_metrics(#{type}) failed: #{Exception.message(e)}")
      {:error, :read_failed}
  catch
    kind, reason ->
      Logger.warning("#{__MODULE__}.recent_metrics(#{type}) threw #{kind}: #{inspect(reason)}")
      {:error, :read_failed}
  end

  # server_id → latest sample value.
  defp latest_value_by_server(metrics) do
    metrics
    |> Enum.group_by(& &1.server_id)
    |> Map.new(fn {server_id, rows} ->
      {server_id, Enum.max_by(rows, & &1.recorded_at, DateTime).value}
    end)
  end

  defp build_finding(server_id, metric, server_by_id, host_mem) do
    server = Map.get(server_by_id, server_id)
    server_name = (server && server.name) || "unknown-#{server_id}"
    swap_pct = Float.round(metric.value, 1)
    mem_pct = Float.round(host_mem, 1)

    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: server_name,
        severity: :warning,
        # Says what was measured and what it does NOT mean. The previous wording
        # ("active memory pressure") was the thing that kept being believed.
        message:
          "#{server_name}: zram swap #{swap_pct}% AND host RAM #{mem_pct}% — both exhausted, " <>
            "which parked zram cannot explain. Not the usual near-full zram: check the " <>
            "workload, not the swap number. An actual kill would fire VmOomKilled.",
        metadata: %{
          "server" => server_name,
          "swap_percent" => metric.value,
          "swap_device" => "zram",
          "host_mem_percent" => host_mem,
          "trigger" => "ram_exhausted",
          "recorded_at" => metric.recorded_at && DateTime.to_iso8601(metric.recorded_at)
        }
      }
    ]
  end
end

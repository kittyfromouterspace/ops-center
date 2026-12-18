defmodule OpsCenter.Monitoring.Rules.VmMemoryPressure do
  @moduledoc """
  B-053 / **B-150**: **a VM is actually starved for memory.**

  ## What this measures (and why it changed)

  This rule keys off cgroup v2 **`memory.pressure` PSI** (`some avg10`) —
  "% of the last 10s the VM's cgroup stalled waiting on memory reclaim" —
  not a memory *utilization* percentage.

  The B-053 original fired on `mem_used_mb / mem_total_mb`. That is a
  *utilization proxy*: it depends on the guest reporting, and a high
  utilization near the cap does **not** mean the VM is starved — a VM sitting
  on reclaimable page cache reads "full" while being perfectly healthy.
  (The cgroup-`anon` variant was worse still — Firecracker charges the guest's
  own page cache to host `anon`, so build_agent idle read 81% while the guest
  was at 5%; see `ReplicaState.mem_pct/1`.)

  PSI is the purpose-built signal (B-117 Phase 2.5, already flowing in
  `ReplicaState.psi_mem_some_avg10`):

    * host-side — no guest cooperation, immune to the anon/cache confusion;
    * a cache-warm-but-fine VM (build_agent idle) reads ~0 and does **not** trip;
    * it is exactly "is this VM stalling on memory reclaim right now."

  Guest-reported memory (`mem_used_mb`/`mem_total_mb`, the B-149 surface) rides
  along in the message/metadata as **secondary context** — useful for "how
  full" once PSI says "stalling" — but it is no longer the threshold.

  ## Thresholds (B-150 — start conservative, tune against a quiet week, §05)

  | Tier   | `psi_mem_some_avg10` | Rationale |
  |--------|----------------------|-----------|
  | Notify | ≥ #{10.0}%          | Real, sustained memory-reclaim stall |
  | Page*  | ≥ #{25.0}%          | Severe stall — the VM is thrashing |

  *`route` is `:notify` (a memory-starved single VM is not a user-visible
  outage on its own — `AllReplicasDown` owns that); `:critical` findings are
  the in-page severity, not a page tier.

  `cgroup_oom_kill` (cumulative) is **not** a threshold — a single historic OOM
  would pin the alert red forever (the same trap `pressure_summary/1` avoids).
  It rides along in the message/metadata as context; a *real* OOM is preceded
  by severe reclaim stall, so it surfaces as a `:critical` PSI finding that
  names the kill count.

  ## Quiet cases (by design)

    * `psi_mem_some_avg10` nil — no cgroup data (pre-B-117 fusebox, unreadable
      file, or in-VM-only heartbeat). Unknown is not pressure.
    * Replica `health` in `:down`/`:missing`/`:unknown` — `AllReplicasDown`
      owns those.

  Ships in `:shadow` until 2026-06-25; promote to `:notify` after a clean week.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :gap, action: nil, note: "Needs a bounded memory_mb resize action (update_project is forbidden)."}

  # PSI `some avg10` stall thresholds (% of last 10s stalled on memory reclaim).
  @warn_stall 10.0
  @crit_stall 25.0

  @impl true
  def runbook_path, do: "vm-capacity.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-06-25 00:00:00Z]

  @impl true
  def evaluate do
    with {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, projects} <- safe_read(Project),
         {:ok, servers} <- safe_read(Server) do
      slug_by_id = Map.new(projects, &{&1.id, &1.slug})
      name_by_id = Map.new(servers, &{&1.id, &1.name})

      replicas
      |> Enum.reject(&skip?/1)
      |> Enum.flat_map(fn replica ->
        slug = Map.get(slug_by_id, replica.project_id, "?")
        name = Map.get(name_by_id, replica.server_id, "?")
        finding_for(replica, slug, name)
      end)
    else
      _ -> []
    end
  end

  @doc """
  Pure core — the finding (if any) for one replica that already passed
  `skip?/1`. Severity comes from `severity_for/1` on the PSI stall; guest
  memory % and the cumulative OOM-kill count are carried as context only.
  Separated from `evaluate/0` so tests need no DB.
  """
  def finding_for(replica, slug, name) do
    stall = replica.psi_mem_some_avg10

    case severity_for(stall) do
      nil ->
        []

      severity ->
        mem_pct = ReplicaState.mem_pct(replica)
        oom = replica.cgroup_oom_kill || 0

        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: "#{slug}/#{name}",
            severity: severity,
            message:
              "VM #{slug}/#{name} stalling on memory reclaim — PSI mem #{pct1(stall)}%" <>
                guest_suffix(mem_pct, replica) <>
                avail_suffix(replica.mem_available_mb) <>
                oom_suffix(oom),
            metadata: %{
              "project_slug" => slug,
              "server_name" => name,
              "psi_mem_some_avg10" => stall,
              "guest_mem_pct" => mem_pct && round(mem_pct),
              "guest_mem_used_mb" => replica.mem_used_mb,
              "guest_mem_total_mb" => replica.mem_total_mb,
              # B-149: guest MemAvailable — "how much headroom the guest sees."
              "guest_mem_available_mb" => replica.mem_available_mb,
              "oom_kill" => oom,
              "recommended_action" => "Increase Project.memory_mb and trigger apply_config."
            }
          }
        ]
    end
  end

  @doc """
  Severity from the PSI memory stall %: `nil` (quiet) / `:warning` / `:critical`.
  Public + pure for tests. A non-number (nil) is quiet.
  """
  def severity_for(stall) when is_number(stall) and stall >= @crit_stall, do: :critical
  def severity_for(stall) when is_number(stall) and stall >= @warn_stall, do: :warning
  def severity_for(_), do: nil

  @impl true
  def remediation_hint do
    "This VM is stalling on memory reclaim (PSI), not merely high-utilization. " <>
      "Increase memory_mb on the project and trigger apply_config; if it OOM-kills, " <>
      "the count is in the alert. See runbook vm-capacity.md."
  end

  # Skip when health is bad or there is no cgroup PSI data (in-VM-only heartbeat
  # or pre-B-117 fusebox). PSI is the only threshold — guest mem is context.
  defp skip?(replica) do
    replica.health in [:down, :missing, :unknown] or
      not is_number(replica.psi_mem_some_avg10)
  end

  defp guest_suffix(nil, _replica), do: ""

  defp guest_suffix(mem_pct, replica),
    do: " (guest mem #{round(mem_pct)}% — #{replica.mem_used_mb}/#{replica.mem_total_mb} MB)"

  defp avail_suffix(mb) when is_integer(mb), do: " · #{mb} MB MemAvailable"
  defp avail_suffix(_), do: ""

  defp oom_suffix(0), do: ""
  defp oom_suffix(n), do: " · #{n} OOM-kill(s) in this VM's cgroup"

  # (nil clause removed: Elixir 1.20's type system proves callers pass a loaded
  # memory percentage, so the "?" fallback was unreachable)
  defp pct1(v) when is_number(v), do: :erlang.float_to_binary(v / 1, decimals: 1)
end

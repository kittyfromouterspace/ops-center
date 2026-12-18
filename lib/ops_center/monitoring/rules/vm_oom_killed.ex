defmodule OpsCenter.Monitoring.Rules.VmOomKilled do
  @moduledoc """
  **A process was actually OOM-killed in a VM's cgroup** (B-1044).

  This is the memory signal worth waking someone for. The kernel has already
  killed something; there is nothing to predict and no threshold to argue about.

  ## Why this rule did not exist until now

  `cgroup_oom_kill` has been collected on the fusebox heartbeat since B-117 and
  consumed by nothing. `VmMemoryPressure` deliberately declines to alert on it,
  and its reasoning is correct: the counter is **cumulative**, so a threshold on
  the raw value pins a VM red forever after one historic OOM. It therefore rides
  along as context and nobody is told when it moves.

  The fix is to alert on the **delta**, not the value: the count went up inside
  the window, so a kill happened inside the window.

  ## Counter resets

  The counter lives in the VM's cgroup, so it resets to 0 on every VM restart
  (a fresh cgroup — noted in `ReplicaUsageSample`'s moduledoc). A naive
  `latest - earliest` therefore goes NEGATIVE across a restart and silently
  swallows real kills. `increase_across/1` walks consecutive samples instead and
  treats a decrease as a reset, counting the post-reset value as new kills. A VM
  that OOMs, dies, restarts and OOMs again is exactly the case that matters most,
  and it is the one a subtraction would report as "nothing happened".

  ## Why this is a page and swap occupancy is not

  The rule this replaces in practice — `HostSwapHigh`'s `:climbing` arm — fired
  on deploy churn and called it "active memory pressure" while host RAM sat at
  65% and PSI at ~0 (see B-1044 and that module's moduledoc). Occupancy of a
  zram device is a design property, not an incident. An OOM kill is an incident,
  and until now it was the one memory event the fleet could NOT tell you about.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaUsageSample
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  require Ash.Query
  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :gap, action: nil, note: "Same bounded memory_mb resize as vm_memory_pressure, after finding what grew."}

  # How far back a kill still counts as "now". Long enough that a kill is never
  # missed between monitoring ticks, short enough that the alert clears on its
  # own once the VM settles.
  @window_seconds 1800

  @impl true
  def runbook_path, do: "vm-capacity.md"

  @impl true
  def route, do: :page

  @impl true
  def slo_id, do: "F"

  # Ships in shadow only long enough to prove the RESET handling on real data —
  # there is no threshold here to validate, so this window is about plumbing, not
  # tuning. Graduate by confirming that VM restarts (which zero the counter) did
  # not manufacture phantom kills.
  @impl true
  def shadow_until, do: ~U[2026-08-13 00:00:00Z]

  @impl true
  def remediation_hint do
    "The kernel OOM-killed a process inside this VM's cgroup — this already happened, " <>
      "it is not a prediction. Find what grew: per-VM cgroup memory (cgroup_mem_peak_mb) " <>
      "and PSI (VmMemoryPressure) on the same replica. Then either raise Project.memory_mb " <>
      "and apply_config, or cap the workload (MEILI_MAX_INDEXING_MEMORY, queue concurrency, " <>
      "DuckDB/parse batch size). Note host swap occupancy is NOT evidence here — these hosts " <>
      "run zram and sit near-full by design. See runbook vm-capacity.md."
  end

  @impl true
  def evaluate do
    cutoff = DateTime.shift(DateTime.utc_now(), second: -@window_seconds)

    with {:ok, samples} <- recent_samples(cutoff),
         {:ok, projects} <- safe_read(Project),
         {:ok, servers} <- safe_read(Server) do
      findings_from(
        samples,
        Map.new(projects, &{&1.id, &1.slug}),
        Map.new(servers, &{&1.id, &1.name})
      )
    else
      _ -> []
    end
  end

  @doc """
  Pure core: group samples per replica, compute the OOM increase across the
  window, and emit one finding per replica that killed something. Public so
  tests can drive it without a DB.
  """
  @spec findings_from([map()], map(), map()) :: [Finding.t()]
  def findings_from(samples, slug_by_id, name_by_id) do
    samples
    |> Enum.group_by(&{&1.project_id, &1.server_id})
    |> Enum.flat_map(fn {{project_id, server_id}, rows} ->
      slug = Map.get(slug_by_id, project_id, "?")
      name = Map.get(name_by_id, server_id, "?")

      case increase_across(rows) do
        n when n > 0 -> [finding(slug, name, n, rows)]
        _ -> []
      end
    end)
  end

  @doc """
  Kills that happened across these samples, reset-aware.

  Walks consecutive samples in time order. A rise is new kills. A DROP means the
  VM restarted into a fresh cgroup, so the new value is itself new kills rather
  than a negative delta. Public + pure — this is the whole correctness argument
  of the rule and it is worth testing directly.
  """
  @spec increase_across([map()]) :: non_neg_integer()
  def increase_across(rows) do
    rows
    |> Enum.sort_by(& &1.inserted_at, DateTime)
    |> Enum.map(&(&1.cgroup_oom_kill || 0))
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.reduce(0, fn
      [prev, curr], acc when curr >= prev -> acc + (curr - prev)
      # curr < prev → fresh cgroup after a restart; everything in it is new.
      [_prev, curr], acc -> acc + curr
    end)
  end

  defp finding(slug, name, kills, rows) do
    latest = Enum.max_by(rows, & &1.inserted_at, DateTime)

    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{slug}/#{name}",
      # One kill is already an outage-shaped event for whatever got killed.
      severity: :critical,
      message:
        "VM #{slug}/#{name}: #{kills} process(es) OOM-killed in the last " <>
          "#{div(@window_seconds, 60)} min — the kernel already killed something, " <>
          "this is not a headroom warning",
      metadata: %{
        "project_slug" => slug,
        "server_name" => name,
        "oom_kills_in_window" => kills,
        "window_min" => div(@window_seconds, 60),
        "cgroup_oom_kill_latest" => latest.cgroup_oom_kill,
        "cgroup_mem_peak_mb" => Map.get(latest, :cgroup_mem_peak_mb),
        "observed_at" => latest.inserted_at && DateTime.to_iso8601(latest.inserted_at)
      }
    }
  end

  # B-447 discipline: filter in the query. The samples table is append-only and
  # large; a bare read would pull all of history into the BEAM every tick.
  defp recent_samples(cutoff) do
    ReplicaUsageSample
    |> Ash.Query.filter(inserted_at > ^cutoff and not is_nil(cgroup_oom_kill))
    |> Ash.read(authorize?: false)
  rescue
    e ->
      Logger.warning("#{__MODULE__}.recent_samples failed: #{Exception.message(e)}")
      {:error, :read_failed}
  catch
    kind, reason ->
      Logger.warning("#{__MODULE__}.recent_samples threw #{kind}: #{inspect(reason)}")
      {:error, :read_failed}
  end
end

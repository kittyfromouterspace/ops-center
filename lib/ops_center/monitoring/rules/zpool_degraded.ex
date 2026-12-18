defmodule OpsCenter.Monitoring.Rules.ZpoolDegraded do
  @moduledoc """
  B-852: **a zpool is not ONLINE.**

  ## The gap

  `HostFact.pools[].health` has been collected since B-434, is stored, and is
  exposed via the `host_facts` MCP tool. **Nothing has ever read it.** Every
  storage rule and both storage convergers key on percentages —
  `worst_pool_cap_pct`, meili mount %, snapshot bytes. So a pool that goes
  `DEGRADED` or `FAULTED` is silent, and stays silent, on hosts where every
  byte we own lives on ZFS.

  Same shape as B-821's `last_backup_at` (a column, rendered by three LiveViews,
  written by nothing) and B-836's default-deny gap: the schema for catching it
  was already there, wired to nothing.

  ## Why geometry decides the severity

  `health` alone cannot tell you how bad this is, and using one severity for
  both cases would be wrong in one direction or the other:

    * **a fault on a redundant pool is a degraded pool.** A mirror lost a leg;
      replace the disk, resilver, no data is at risk. Urgent-ish, not an
      emergency — but it MUST be seen, because the second failure is the one
      that costs everything and nothing would have said a word about the first.
    * **a fault on a NON-redundant pool is data loss.** There is no second copy.
      Nothing to resilver from.

  Measured 2026-07-30: several hosts run every pool as a mirror. a compute host carries
  two single-disk data pools by deliberate design — `hot` (every VM instance on
  that host) and `cold` (artifacts, VictoriaLogs). Its `host_vars` reason it
  through explicitly as "the firecracker/regenerable tier", which is a sound
  trade AND exactly why an operator paged at 3am needs the alert to say which
  kind of pool this is rather than leaving them to remember.

  ## Deliberately NOT a standing hygiene alert

  This does **not** fire merely because a pool lacks redundancy. a compute host would
  then be permanently amber, and an always-amber hygiene signal teaches people
  to ignore hygiene signals — the `be_build_agent` failure (B-819) that B-826
  and B-836 both had to design around. The geometry is a *fact carried into the
  alert*, not a reason to raise one.

  ## Fires when

  Any pool on a FRESH host fact reports a health other than `ONLINE`. `:critical`
  when that pool has no redundancy or the state is unrecoverable-sounding;
  `:warning` for a redundant pool that can be resilvered. Unknown geometry is
  treated as the WORSE case — "I could not read the shape" must not soften a
  real fault.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation, do: %{owner: :human, action: nil, note: "Disk replacement / data-loss judgement."}

  # The pump is ~60s. A stale fact describes a host we are no longer hearing
  # from, which is `FuseboxHostHealth`'s business, not this rule's.
  @stale_after_seconds 600

  # ZFS health states. ONLINE is the only good one; the rest differ in how much
  # is already lost rather than in whether something is wrong.
  @unrecoverable ~w(FAULTED UNAVAIL REMOVED SUSPENDED)

  @impl true
  def runbook_path, do: "zpool-degraded.md"

  @impl true
  def route, do: :notify

  @impl true
  def remediation_hint do
    "A zpool is not ONLINE. `zpool status -v <pool>` on the host names the failed " <>
      "device and whether a resilver is running. On a REDUNDANT pool: replace the " <>
      "disk and let it resilver. On a NON-REDUNDANT pool there is nothing to " <>
      "resilver from — the pool's contents are gone or going, so the question is " <>
      "what has to be rebuilt from elsewhere. Runbook: zpool-degraded.md."
  end

  @impl true
  def evaluate do
    case safe_read(HostFact) do
      {:ok, facts} -> facts |> Enum.filter(&fresh?/1) |> Enum.flat_map(&findings_for/1)
      _ -> []
    end
  end

  @doc """
  Pure per-host decision core. `evaluate/0` is the DB-reading shell. Public for
  testing.
  """
  @spec findings_for(map()) :: [Finding.t()]
  def findings_for(fact) do
    (fact.pools || [])
    |> Enum.filter(&unhealthy?/1)
    |> Enum.map(&finding(fact.server_name, &1))
  end

  defp unhealthy?(pool) do
    case Map.get(pool, "health") do
      h when is_binary(h) -> String.upcase(h) != "ONLINE"
      _ -> false
    end
  end

  defp finding(server, pool) do
    name = Map.get(pool, "name", "unknown")
    health = pool |> Map.get("health", "UNKNOWN") |> String.upcase()
    redundant = Map.get(pool, "redundant")

    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{name}/#{server}",
      severity: severity(health, redundant),
      message:
        "zpool #{name} on #{server} is #{health} — #{consequence(redundant)}" <>
          holds(pool),
      metadata: %{
        "server" => server,
        "pool" => name,
        "health" => health,
        "redundant" => redundant,
        "vdev_type" => Map.get(pool, "vdev_type"),
        "rotational" => Map.get(pool, "rotational"),
        "devices" => Map.get(pool, "devices"),
        "cap_pct" => Map.get(pool, "cap_pct"),
        "remediation_hint" => remediation_hint()
      }
    }
  end

  # A redundant pool that is merely DEGRADED can be resilvered — loud, not
  # critical. Everything else is critical: no redundancy means no second copy,
  # and an unrecoverable state means the loss has already happened.
  #
  # `redundant == nil` (geometry unreadable, or a fusebox predating B-852) is
  # treated as NOT redundant. Failing toward the louder severity is the right
  # direction for a rule about data loss.
  defp severity(health, true) when health not in @unrecoverable, do: :warning
  defp severity(_health, _redundant), do: :critical

  defp consequence(true), do: "the pool is redundant, so this is a degraded mirror: replace the device and resilver"

  defp consequence(false),
    do: "this pool has NO REDUNDANCY, so there is nothing to resilver from — treat its contents as lost"

  defp consequence(_),
    do:
      "its redundancy could not be determined, so assume there is nothing to resilver from until `zpool status` says otherwise"

  # Name what the pool carries when we know it, so the alert answers "how bad is
  # this" without a second lookup.
  defp holds(pool) do
    if Map.get(pool, "rotational") do
      " (spinning disk)"
    else
      ""
    end
  end

  defp fresh?(%{collected_at: %DateTime{} = ts}),
    do: DateTime.diff(DateTime.utc_now(), ts, :second) < @stale_after_seconds

  defp fresh?(_), do: false
end

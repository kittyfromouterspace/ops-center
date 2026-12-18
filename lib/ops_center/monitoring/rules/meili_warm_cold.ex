defmodule OpsCenter.Monitoring.Rules.MeiliWarmCold do
  @moduledoc """
  B-2213: **a Meili host went back into the search pool without a finished
  prewarm**, so customers pay for its cold page cache.

  B-1958 holds a freshly activated host out of the pool while `Fusebox.MeiliWarm`
  prewarms it, but never for longer than `MeiliReplication.warm_max_ms/0`
  (15 min): leaving the site on one host indefinitely is worse than a cold host.
  That return is correct, and until this rule it was silent: the only trace was
  a `Logger.warning`, and a cold return showed up as a latency spike nobody
  could explain.

  Raised once by `MeiliReplication` at the `:return` step, never by the
  monitoring tick, when the host's warm status at that moment is:

    * `:running`: the cap forced the return while the prewarm still ran;
    * `:failed`: the prewarm helper failed (or died mid-run).

  A finished prewarm (`:done`) is silent, and so is a host with no prewarm at
  all (`:absent`, an older fusebox, an unreadable reply), since warming is an
  optimisation and those hosts never had it.

  ## Why an event TTL

  The return is an instant. The alert should be seen and then go away; the next
  activation (4 h cadence, B-1959) either warms properly or raises it again. A
  6 h TTL covers one cadence without resolve logic, and the rule stays out of
  `Monitoring.Registry` so the dispatch sweep never resolves it by absence.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Monitoring.Finding

  @impl true
  def remediation,
    do: %{
      owner: :human,
      action: nil,
      note: "Capacity or IO: why could the host not warm within warm_max_ms (page cache, competing reads)."
    }

  @impl true
  def runbook_path, do: "meilisearch.md"

  @impl true
  def route, do: :notify

  @impl true
  def event_ttl_ms, do: to_timeout(hour: 6)

  @impl true
  def remediation_hint do
    "The host is serving search with a cold page cache, so expect slow queries until it warms " <>
      "under traffic. Check the meili_warm log line for this return (pread_s, replay passes) " <>
      "and compare with recent rolls on the same host. A cap hit on server4 usually means " <>
      "page cache shared with the builder or build VMs (B-1960); a failure names the helper's " <>
      "error in the warm status. See meilisearch.md §Warm-before-ready."
  end

  @impl true
  def evaluate, do: []

  @doc """
  The finding for a host returned to the pool, or `nil` when it came back warm
  or never had a prewarm (pure). `warm` is `Fusebox.MeiliWarm.status/1`'s shape.
  """
  @spec finding(String.t(), term(), non_neg_integer()) :: Finding.t() | nil
  def finding(server, warm, max_ms)

  def finding(server, %{state: :running} = warm, max_ms) do
    build(
      server,
      "#{server} rejoined the Meili search pool with its prewarm still running after " <>
        "#{div(max_ms, 60_000)} min (the cap): it is serving with a partly cold page cache",
      "capped",
      warm
    )
  end

  def finding(server, %{state: :failed} = warm, _max_ms) do
    build(
      server,
      "#{server} rejoined the Meili search pool after its prewarm FAILED: it is serving " <>
        "with a cold page cache",
      "failed",
      warm
    )
  end

  def finding(_server, _warm, _max_ms), do: nil

  defp build(server, message, outcome, warm) do
    %Finding{
      rule_module: __MODULE__,
      scope_key: server,
      severity: :warning,
      message: message,
      metadata: %{
        "server" => server,
        "outcome" => outcome,
        "warm_status" => Map.get(warm, :status) || %{}
      }
    }
  end
end

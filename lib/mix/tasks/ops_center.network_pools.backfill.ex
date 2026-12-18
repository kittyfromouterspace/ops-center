defmodule Mix.Tasks.OpsCenter.NetworkPools.Backfill do
  @shortdoc "Create/right-size ServerNetworkPool rows for every project."

  @moduledoc """
  Ensures every `(project, server)` pair that runs a VM has a correctly-sized
  `ServerNetworkPool`, sizing the block from the project's co-located placement
  count (B-463).

  Delegates to `OpsCenter.ControlPlane.NetworkPoolPlanner.reconcile_all/1`, which:

    * creates a missing pool (so onboarding a project — including a reuse/dependent
      one with `vm_ip: nil` — never falls through to Fusebox's unreserved
      self-derive),
    * widens a pool that is too small for its placement count (a co-located
      project needs more than the legacy `/29`),
    * leaves a correctly-sized pool untouched, and
    * carves every block disjoint from all other pools and reserved static IPs.

  Idempotent and safe to re-run. The same logic runs periodically as
  `OpsCenter.Jobs.NetworkPoolBackstop`; this task is the onboarding / manual entry.

      mix ops_center.network_pools.backfill --dry-run
      mix ops_center.network_pools.backfill
  """

  use Mix.Task

  alias OpsCenter.ControlPlane.NetworkPoolPlanner

  @impl Mix.Task
  def run(argv) do
    {opts, _, _} = OptionParser.parse(argv, strict: [dry_run: :boolean])
    Mix.Task.run("app.start")

    case NetworkPoolPlanner.reconcile_all(dry_run: opts[:dry_run] || false) do
      {:ok, results} ->
        Enum.each(results, fn {action, desc} ->
          Mix.shell().info("  #{action}: #{desc}")
        end)

        tally = Enum.frequencies_by(results, &elem(&1, 0))

        Mix.shell().info("""

        Network pool backfill complete:
          Created:   #{Map.get(tally, :created, 0)}
          Widened:   #{Map.get(tally, :widened, 0)}
          Unchanged: #{Map.get(tally, :unchanged, 0)}
          Skipped:   #{Map.get(tally, :skipped, 0)}
          Errors:    #{Map.get(tally, :error, 0)}
        """)

      {:error, reason} ->
        Mix.shell().error("Network pool backfill failed to read base data: #{inspect(reason)}")
    end
  end
end

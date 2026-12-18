defmodule Mix.Tasks.OpsCenter.ControlPlane.PruneOrphanedIntents do
  @shortdoc "Remove decommissioned server names from ProjectIntent.replica_servers."

  @moduledoc """
  Drops replica_server entries that don't correspond to any row in the
  `Servers` table. If an intent is left with no replicas, it is paused.

      mix ops_center.control_plane.prune_orphaned_intents          # dry run
      mix ops_center.control_plane.prune_orphaned_intents --apply  # writes

  B-4852: a dry run is the default; `--dry-run` wins over `--apply`.

  Safe to re-run.
  """

  use Mix.Task

  @doc false
  def dry_run?(argv) do
    {opts, _, _} = OptionParser.parse(argv, strict: [dry_run: :boolean, apply: :boolean])
    Keyword.get(opts, :dry_run, false) or not Keyword.get(opts, :apply, false)
  end

  @impl Mix.Task
  def run(argv) do
    opts = [dry_run: dry_run?(argv)]
    Mix.Task.run("app.start")

    # B-011: route through the control-plane pool (no-op in test).
    OpsCenter.ControlPlane.activate_pool()

    {:ok, summary} = OpsCenter.ControlPlane.PruneOrphanedIntents.run(opts)

    Mix.shell().info("control-plane prune_orphaned_intents: #{inspect(summary)}")
  end
end

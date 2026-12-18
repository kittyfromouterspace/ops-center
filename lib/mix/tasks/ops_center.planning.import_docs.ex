defmodule Mix.Tasks.OpsCenter.Planning.ImportDocs do
  @shortdoc "Seed Planning.Document rows from the baked corpus (dev wrapper)."

  @moduledoc """
  Dev/local backfill of `OpsCenter.Planning.Document` from the allow-listed
  narrative corpus (B-295). Thin wrapper over
  `OpsCenter.Planning.Seed.seed_docs/0`, which compile-bakes the files — so the
  same logic runs in prod with no `mix` and no filesystem.

      mix ops_center.planning.import_docs
  """

  use Mix.Task

  alias OpsCenter.Planning.Seed

  @impl Mix.Task
  def run(_argv) do
    Mix.Task.run("app.start")
    %{seeded: seeded, failed: failed} = Seed.seed_docs()
    Mix.shell().info("seeded #{seeded} documents (#{failed} failed)")
    if failed > 0, do: exit({:shutdown, 1})
  end
end

defmodule OpsCenter.Steps.AshCodegen do
  @moduledoc """
  Quality gate step: `mix ash_postgres.generate_migrations --check`.

  Fails when a resource change has no matching migration. Note that this
  check reads files on disk INCLUDING untracked ones — which is why it is
  paired with `MigrationsStaged`, the check that catches the 2026-07-26
  break (`--check` passed while main was missing the generated files).
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    Shell.run("mix", ["ash_postgres.generate_migrations", "--check"], cd: opts[:cwd])
  end
end

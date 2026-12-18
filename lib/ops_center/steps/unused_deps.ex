defmodule OpsCenter.Steps.UnusedDeps do
  @moduledoc """
  Quality gate step: prune unused dependencies from the lockfile.

  Delegates to `OpsCenter.Runtime.QualityGate.Steps.UnusedDeps`.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @impl true
  def run(opts), do: OpsCenter.Runtime.QualityGate.Steps.UnusedDeps.run(opts)
end

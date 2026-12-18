defmodule OpsCenter.Steps.DepsAudit do
  @moduledoc """
  Quality gate step: dependency vulnerability audit (dev env).

  Delegates to `OpsCenter.Runtime.QualityGate.Steps.DepsAudit`. The
  advisory ignored in `.check.exs` (decimal pin, see AGENTS.md) is
  honoured by the task's own config.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @impl true
  def run(opts), do: OpsCenter.Runtime.QualityGate.Steps.DepsAudit.run(opts)
end

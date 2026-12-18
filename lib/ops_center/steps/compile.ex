defmodule OpsCenter.Steps.Compile do
  @moduledoc """
  Quality gate step: compile with warnings-as-errors (dev).

  Delegates to the canonical shared implementation
  (`OpsCenter.Runtime.QualityGate.Steps.Compile`, distilled from this
  repo's original step). Kept as a local module name so the standalone
  step table and phase wiring stay stable.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @impl true
  def run(opts), do: OpsCenter.Runtime.QualityGate.Steps.Compile.run(opts)
end

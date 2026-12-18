defmodule OpsCenter.Steps.Sobelow do
  @moduledoc """
  Quality gate step: Sobelow security scan (dev env).

  Delegates to `OpsCenter.Runtime.QualityGate.Steps.Sobelow`.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @impl true
  def run(opts), do: OpsCenter.Runtime.QualityGate.Steps.Sobelow.run(opts)
end

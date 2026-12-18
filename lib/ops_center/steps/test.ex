defmodule OpsCenter.Steps.Test do
  @moduledoc """
  Quality gate step: the full test suite.

  Delegates to `OpsCenter.Runtime.QualityGate.Steps.Test`.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @impl true
  def run(opts), do: OpsCenter.Runtime.QualityGate.Steps.Test.run(opts)
end

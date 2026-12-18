defmodule OpsCenter.Steps.Format do
  @moduledoc """
  Quality gate step: apply `mix format` (report rewrites, never red for
  style).

  Delegates to the canonical shared implementation in
  `OpsCenter.Runtime.QualityGate.Steps.Format` — distilled from this
  repo's original step, which invented the apply-and-report semantics.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Steps.Format

  @impl true
  def run(opts), do: Format.run(opts)

  @impl true
  def fix(opts), do: Format.fix(opts)
end

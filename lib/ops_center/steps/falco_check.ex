defmodule OpsCenter.Steps.FalcoCheck do
  @moduledoc """
  Quality gate step: `MIX_ENV=dev mix falco.check`.

  The Falco overrides layer onto the vendored upstream ruleset via
  `append: true`, so a ruleset refresh never conflicts textually. The
  thing that DOES break is upstream renaming or removing a macro we
  append to — which Falco treats as a hard load error at startup, i.e.
  discovered on the host, after deploy, by a restart that then has no
  rules. Structural (no falco binary needed), so it belongs in the gate.

  Warnings (an exception upstream may have absorbed) are advisory, not
  blocking — they surface in the step's output so a ruleset bump is a
  prompt to delete one of ours.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    result = Shell.run("mix", ["falco.check"], cd: opts[:cwd], env: %{"MIX_ENV" => "dev"})

    warnings =
      result.output
      |> String.split("\n")
      |> Enum.filter(&String.contains?(String.downcase(&1), "warning"))

    output =
      if warnings == [] do
        result.output
      else
        result.output <> "\n\nAdvisory warnings (not blocking):\n" <> Enum.join(warnings, "\n")
      end

    %{result | output: output}
  end
end

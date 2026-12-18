defmodule OpsCenter.Steps.CheckDeps do
  @moduledoc """
  Quality gate step: `mix opscenter.check_deps`.

  Direct dependencies should be up to date or tracked in
  `docs/dependency-debt.md` — so a stale pin is a decision, not an
  accident.

  A lagging dep is a WARNING, not a gate failure: Hex publishing a release
  is not something a change did, and as an error it turned the gate red on
  main for every change (ash_ai 1.1.1 → 1.3.0, 2026-10-21). The warning
  keeps surfacing it; the dependency lanes bump it. The task failing to run
  at all (deps won't load, no Hex) is still an error.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @lagging "Direct deps lagging behind latest"

  @impl true
  def run(opts) do
    opts[:cwd] |> then(&Shell.run("mix", ["opscenter.check_deps"], cd: &1)) |> classify()
  end

  @doc false
  def classify(%{status: :error, output: output} = result) when is_binary(output) do
    if String.contains?(output, @lagging), do: %{result | status: :warning}, else: result
  end

  def classify(result), do: result
end

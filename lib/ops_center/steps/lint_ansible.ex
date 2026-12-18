defmodule OpsCenter.Steps.LintAnsible do
  @moduledoc """
  Quality gate step: `mix opscenter.lint_ansible`.

  Skipped, not failed, where `ansible-lint` is not installed (the
  coding_agent VM, 2026-10-21): a missing linter says nothing about the
  change, and failing on it made the gate red for every agent run on
  ops_center — no ticket could pass it. The skip is reported as such, so
  nobody reads it as "lint passed".
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    if linter_available?(opts) do
      Shell.run("mix", ["opscenter.lint_ansible"], cd: opts[:cwd])
    else
      %{status: :skip, output: "ansible-lint not installed — Ansible lint skipped", error: nil}
    end
  end

  @doc false
  def linter_available?(opts),
    do: Keyword.get_lazy(opts, :ansible_lint?, fn -> System.find_executable("ansible-lint") != nil end)
end

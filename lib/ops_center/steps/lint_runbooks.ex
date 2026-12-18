defmodule OpsCenter.Steps.LintRunbooks do
  @moduledoc """
  Quality gate step: `mix opscenter.lint_runbooks`.

  Runbooks carry internal host names and IPs that must not ship. Warnings
  are advisory (a banned phrase inside a code block is usually fine);
  the step fails on the task's own exit code, which is what the precommit
  profile honours.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    Shell.run("mix", ["opscenter.lint_runbooks"], cd: opts[:cwd])
  end
end

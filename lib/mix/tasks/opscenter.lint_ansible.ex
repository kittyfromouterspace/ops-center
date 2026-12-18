defmodule Mix.Tasks.Opscenter.LintAnsible do
  @moduledoc """
  Runs ansible-lint on the infrastructure directory.

  Usage:

      mix opscenter.lint_ansible

  Exit code 0 if linting passes, non-zero if any issues are found.
  """

  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    infra_dir = "infrastructure"

    if !File.dir?(infra_dir) do
      Mix.shell().error("Directory #{infra_dir} not found")
      exit({:shutdown, 1})
    end

    Mix.shell().info("Running ansible-lint on #{infra_dir}/ ...")

    case System.cmd("ansible-lint", ["."], cd: infra_dir, stderr_to_stdout: true) do
      {output, 0} ->
        Mix.shell().info(output)
        Mix.shell().info("✓ Ansible lint passed")

      {output, status} ->
        Mix.shell().error(output)
        exit({:shutdown, status})
    end
  end
end

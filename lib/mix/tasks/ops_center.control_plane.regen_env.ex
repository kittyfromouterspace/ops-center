defmodule Mix.Tasks.OpsCenter.ControlPlane.RegenEnv do
  @shortdoc "Re-render and push env files for a project to all target servers."

  @moduledoc """
  Re-render env files for a project and push them to every server in
  `target_servers`, by RPC into each server's Fusebox host daemon.

      mix ops_center.control_plane.regen_env <slug>
      mix ops_center.control_plane.regen_env --all

  See `docs/future-architecture.md`. Replaces the legacy
  `SshProvisioner.regenerate_env_file/1` push path.
  """

  use Mix.Task

  alias OpsCenter.ControlPlane.EnvWriter
  alias OpsCenter.Domain.Project

  @impl Mix.Task
  def run(argv) do
    {opts, args, _} = OptionParser.parse(argv, strict: [all: :boolean])
    Mix.Task.run("app.start")

    cond do
      Keyword.get(opts, :all) ->
        run_all()

      args == [] ->
        Mix.shell().error("usage: mix ops_center.control_plane.regen_env <slug> | --all")
        exit({:shutdown, 1})

      true ->
        Enum.each(args, &run_one/1)
    end
  end

  defp run_all do
    {:ok, projects} = Ash.read(Project, authorize?: false)

    Enum.each(projects, fn p ->
      Mix.shell().info("[regen_env] #{p.slug}")
      result = EnvWriter.push(p)
      Mix.shell().info("  → #{inspect(result)}")
    end)
  end

  defp run_one(slug) do
    case Project.by_slug(slug, authorize?: false, not_found_error?: false) do
      {:ok, %Project{} = project} ->
        result = EnvWriter.push(project)
        Mix.shell().info("[regen_env] #{slug} → #{inspect(result)}")

      _ ->
        Mix.shell().error("project not found: #{slug}")
        exit({:shutdown, 1})
    end
  end
end

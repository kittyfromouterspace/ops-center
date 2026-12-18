defmodule OpsCenter.Steps.MigrationsStaged do
  @moduledoc """
  Quality gate step: nothing under `priv/repo/migrations/` or
  `priv/resource_snapshots/` is untracked or unstaged.

  This is the B-740 check that actually matters. On 2026-07-26 a migration
  and a resource snapshot were generated but never committed, and
  `generate_migrations --check` PASSED anyway — because it reads the
  files on disk, including untracked ones. The check verified the
  developer's working directory while claiming to verify the repository,
  and main was left unable to generate migrations cleanly.

  Porcelain `XY`: X is the index, Y the worktree. `??` is untracked.
  Anything with a non-blank Y, or untracked, is a file that exists on
  disk but is NOT part of this commit.

  Outside a commit (no staged ref in the repo, e.g. a detached or empty
  checkout) the check degrades to "no untracked migration files" rather
  than reporting every file as unstaged.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @dirs ["priv/repo/migrations", "priv/resource_snapshots"]

  @impl true
  def run(opts) do
    root = opts[:cwd] || File.cwd!()

    case Shell.run("git", ["status", "--porcelain", "--untracked-files=all" | @dirs], cd: root) do
      %{status: :ok, output: output} ->
        dirty =
          output
          |> String.split("\n", trim: true)
          |> Enum.reject(&(&1 == ""))
          |> Enum.filter(&dirty_entry?/1)

        if dirty == [] do
          %{
            status: :ok,
            output: "OK: no untracked or unstaged migration/snapshot files",
            error: nil
          }
        else
          %{
            status: :error,
            output:
              Enum.join(dirty, "\n") <>
                "\nFAIL: migration/snapshot files present but not staged — 'git add' them or\n" <>
                "      delete them. (--check reads files on disk including untracked ones,\n" <>
                "       so it passes while main is missing them: the 2026-07-26 break.)",
            error: {:unstaged_files, length(dirty)}
          }
        end

      %{status: status, output: output} ->
        %{
          status: status,
          output: "git status failed in #{root}:\n" <> output,
          error: :git_failed
        }
    end
  end

  defp dirty_entry?(line) do
    cond do
      String.starts_with?(line, "??") -> true
      String.length(line) < 2 -> false
      true -> String.at(line, 1) != " "
    end
  end
end

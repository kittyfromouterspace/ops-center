defmodule OpsCenter.Monitoring.Runbooks do
  @moduledoc """
  Does a rule's runbook exist? Shared by `Monitoring.Registry` and
  `LogAnalysis.Registry` for their boot-time check.

  Runbooks live in the repo under `infrastructure/runbooks/`. A release does not
  carry that directory, so a filesystem check in prod could never pass: every
  ops_center boot logged CRITICAL "missing runbooks" for every rule (B-2214),
  a line nobody could act on.

  The runbooks do reach the release, though: `Agent.Memory.DocumentSync` bakes
  every `infrastructure/runbooks/*.md` into the build at compile time for the
  agent's document memory. So:

    * a runbook directory on disk (dev, test, CI, a checkout) is checked
      directly. That is also how a test points the check at an empty directory.
    * no directory on disk (a release) means the compile-time set is the truth.
      A rule whose runbook was never written is still missing from it, so the
      prod check stays meaningful instead of being switched off.
  """

  alias OpsCenter.Agent.Memory.DocumentSync

  @repo_prefix "infrastructure/runbooks/"

  @doc "The configured runbook directory (relative to the working directory)."
  def dir, do: Application.get_env(:ops_center, :runbook_dir, "infrastructure/runbooks")

  @doc """
  True when `path` (relative to the runbook directory, e.g. `"disk-high.md"`)
  exists. `compiled` is the compile-time document set, injectable for tests.
  """
  @spec exists?(String.t() | nil, String.t(), [String.t()] | nil) :: boolean()
  def exists?(path, dir \\ dir(), compiled \\ nil)
  def exists?(nil, _dir, _compiled), do: false

  def exists?(path, dir, compiled) when is_binary(path) do
    if File.dir?(dir) do
      File.exists?(Path.join(dir, path))
    else
      (@repo_prefix <> path) in (compiled || compiled_sources())
    end
  end

  defp compiled_sources do
    DocumentSync.configured_sources()
  rescue
    _ -> []
  end
end

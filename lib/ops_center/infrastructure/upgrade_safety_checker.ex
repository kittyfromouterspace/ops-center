defmodule OpsCenter.Infrastructure.UpgradeSafetyChecker do
  @moduledoc """
  Determines whether a hot code upgrade is safe for a given set of changes.

  Analyzes git diffs to detect changes that require a cold deploy (VM swap)
  vs changes that can be hot-upgraded in place.

  Changes that force a cold deploy:
  - Dependency changes (mix.exs, mix.lock)
  - Configuration changes (config/)
  - Release configuration changes (rel/)
  - Database migrations (priv/repo/migrations/)
  - System package changes (packages file)
  - Runtime version changes (.tool-versions)
  - NIF/native code changes (c_src/, native/)
  """

  require Logger

  @cold_deploy_patterns [
    # Dependency changes
    ~r/^mix\.exs$/,
    ~r/^mix\.lock$/,
    # Configuration
    ~r/^config\//,
    # Release config
    ~r/^rel\//,
    # Database migrations
    ~r/^priv\/repo\/migrations\//,
    # System packages
    ~r/^packages$/,
    # Runtime versions
    ~r/^\.tool-versions$/,
    # Native code
    ~r/^c_src\//,
    ~r/^native\//,
    # Docker (affects base image)
    ~r/^Dockerfile$/,
    ~r/^docker\//
  ]

  @type check_result :: :hot | {:cold, String.t()}

  @doc """
  Check whether changes between two git refs are safe for hot upgrade.

  This is designed to run on the Build Agent where the git repo is available.
  Returns `:hot` if safe, or `{:cold, reason}` if a cold deploy is needed.
  """
  @spec check(String.t(), String.t(), String.t()) :: check_result()
  def check(project_dir, old_ref, new_ref) do
    case git_diff_files(project_dir, old_ref, new_ref) do
      {:ok, []} ->
        {:cold, "no changes detected"}

      {:ok, files} ->
        case find_cold_deploy_reason(files) do
          nil -> :hot
          reason -> {:cold, reason}
        end

      {:error, reason} ->
        Logger.warning("[UpgradeSafetyChecker] git diff failed: #{reason}, defaulting to cold")
        {:cold, "could not determine changed files: #{reason}"}
    end
  end

  @doc """
  Quick check based on a list of changed file paths (no git access needed).
  Useful when the file list is already available.
  """
  @spec check_files([String.t()]) :: check_result()
  def check_files([]), do: {:cold, "no changes detected"}

  def check_files(files) do
    case find_cold_deploy_reason(files) do
      nil -> :hot
      reason -> {:cold, reason}
    end
  end

  # --- Private ---

  defp git_diff_files(project_dir, old_ref, new_ref) do
    case System.cmd("git", ["diff", "--name-only", old_ref, new_ref],
           cd: project_dir,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        files = String.split(output, "\n", trim: true)
        {:ok, files}

      {output, _exit_code} ->
        {:error, String.trim(output)}
    end
  end

  defp find_cold_deploy_reason(files) do
    Enum.find_value(files, fn file ->
      Enum.find_value(@cold_deploy_patterns, fn pattern ->
        if Regex.match?(pattern, file) do
          "#{file} changed (matches #{inspect(pattern)})"
        end
      end)
    end)
  end
end

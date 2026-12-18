defmodule Mix.Tasks.Opscenter.LintRunbooks do
  @moduledoc """
  Lints all runbooks under `infrastructure/runbooks/` for required
  headings (proposal §9.3).

  Each paging-rule runbook must have, in this order:

  1. **Symptom**
  2. **Likely Causes**
  3. **Diagnostic Commands**
  4. **Remediation**
  5. **Escalation**

  Usage:

      mix opscenter.lint_runbooks

  Exit code 0 if all runbooks pass, 1 if any are missing required
  headings.
  """

  use Mix.Task

  @required_headings [
    "**Symptom**",
    "**Likely Causes**",
    "**Diagnostic Commands**",
    "**Remediation**",
    "**Escalation**"
  ]

  # B-047: Phrases that indicate stale pre-migration procedures.
  # Runbooks containing these as active instructions (not historical context)
  # must be updated to reflect the current topology.
  @banned_phrases [
    "iptables ",
    "iptables\n",
    "ufw ",
    "ufw\n",
    "manual deploy",
    "scp tarball",
    "scp ",
    "bridge-nf-call-iptables"
  ]

  @impl Mix.Task
  def run(_args) do
    runbook_dir = Application.get_env(:ops_center, :runbook_dir, "infrastructure/runbooks")

    files =
      runbook_dir
      |> Path.join("*.md")
      |> Path.wildcard()

    if files == [] do
      Mix.shell().error("No runbooks found in #{runbook_dir}")
      exit({:shutdown, 1})
    end

    failures =
      Enum.flat_map(files, fn path ->
        case lint_file(path) do
          :ok -> []
          {:error, missing} -> [{path, missing}]
        end
      end)

    if failures == [] do
      Mix.shell().info("✓ All #{length(files)} runbooks pass")
    else
      Mix.shell().error("Runbook lint failures:")

      Enum.each(failures, fn {path, missing} ->
        Mix.shell().error("  #{Path.basename(path)}: missing #{Enum.join(missing, ", ")}")
      end)

      exit({:shutdown, 1})
    end
  end

  defp lint_file(path) do
    content = File.read!(path)
    lines = String.split(content, "\n")

    # B-047: check for banned stale phrases
    banned =
      Enum.flat_map(@banned_phrases, fn phrase ->
        if String.contains?(content, phrase) do
          [phrase]
        else
          []
        end
      end)

    if banned != [] do
      Mix.shell().info("  #{Path.basename(path)}: warning — banned phrases: #{Enum.join(banned, ", ")}")
    end

    # Only lint runbooks that have a **Symptom** heading
    # (procedural runbooks like dependency-upgrade.md are skipped).
    if Enum.any?(lines, &(&1 == "**Symptom**")) do
      headings =
        lines
        |> Enum.filter(&String.starts_with?(&1, "**"))
        |> Enum.map(&String.trim/1)

      missing = Enum.reject(@required_headings, &Enum.member?(headings, &1))

      if missing == [] do
        :ok
      else
        {:error, missing}
      end
    else
      :ok
    end
  end
end

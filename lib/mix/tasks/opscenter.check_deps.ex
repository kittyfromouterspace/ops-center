defmodule Mix.Tasks.Opscenter.CheckDeps do
  @moduledoc """
  Checks direct (explicitly pinned) deps against `docs/dependency-debt.md`.

  If any direct dep is ≥2 minor versions or ≥1 major version behind its
  latest release and *not* listed in the debt table, prints a warning.
  Runs in the gate's precommit profile (`scripts/quality.sh precommit`) to
  flag deps that the monthly upgrade pass (B-025) would catch.

  Usage:

      mix opscenter.check_deps

  Exit code 0 if every lagging dep has a debt entry, 1 otherwise.
  """

  use Mix.Task

  @debt_path "docs/dependency-debt.md"
  @major_versions_behind 1
  @minor_versions_behind 2

  @impl Mix.Task
  def run(_args) do
    project = Mix.Project.config()
    explicit_deps = parse_explicit_deps(project[:deps] || [])

    outdated_lines = fetch_outdated()

    lagging_unlisted =
      outdated_lines
      |> Enum.filter(fn {name, _current, _latest} -> Map.has_key?(explicit_deps, name) end)
      |> Enum.reject(fn {_name, current, latest} -> not lagging?(current, latest) end)
      |> Enum.reject(fn {name, _current, _latest} -> listed_in_debt?(name) end)

    case lagging_unlisted do
      [] ->
        Mix.shell().info("✓ All direct deps are up-to-date or tracked in docs/dependency-debt.md")

      findings ->
        Mix.shell().error("Direct deps lagging behind latest without a docs/dependency-debt.md entry:")

        Enum.each(findings, fn {name, current, latest} ->
          Mix.shell().error("  #{name}  #{current} → #{latest}")
        end)

        Mix.shell().info("")
        Mix.shell().info("Either bump the dep or add an entry to docs/dependency-debt.md.")

        exit({:shutdown, 1})
    end
  end

  defp parse_explicit_deps(deps) do
    Map.new(deps, fn
      {name, _constraint} -> {Atom.to_string(name), true}
      {name, _constraint, _opts} -> {Atom.to_string(name), true}
    end)
  end

  defp fetch_outdated do
    {output, _exit_code} = System.cmd("mix", ["hex.outdated", "--all"], stderr_to_stdout: true)

    output
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case parse_outdated_line(line) do
        {:ok, name, current, latest} -> [{name, current, latest}]
        :skip -> []
      end
    end)
  end

  defp parse_outdated_line(line) do
    trimmed = String.trim(line)

    parts =
      trimmed
      |> String.split(~r/\s{2,}/)
      |> Enum.map(&String.trim/1)

    case parts do
      [name, current, latest, "Update" <> _] ->
        {:ok, name, current, latest}

      [name, _only, current, latest, "Update" <> _] ->
        {:ok, name, current, latest}

      _ ->
        :skip
    end
  end

  defp lagging?(current, latest) do
    {c_major, c_minor, _} = parse_version(current)
    {l_major, l_minor, _} = parse_version(latest)

    major_gap = l_major - c_major
    minor_gap = l_minor - c_minor

    major_gap >= @major_versions_behind or
      (major_gap == 0 and minor_gap >= @minor_versions_behind)
  end

  defp parse_version(ver) do
    case String.split(ver, ".") do
      [maj, min, _pat] ->
        {String.to_integer(maj), String.to_integer(min), 0}

      [maj, min] ->
        {String.to_integer(maj), String.to_integer(min), 0}

      [maj] ->
        {String.to_integer(maj), 0, 0}

      _ ->
        {0, 0, 0}
    end
  end

  defp listed_in_debt?(dep_name) do
    case File.read(@debt_path) do
      {:ok, content} ->
        String.contains?(content, "`#{dep_name}`")

      {:error, _} ->
        false
    end
  end
end

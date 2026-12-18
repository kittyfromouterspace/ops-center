defmodule Mix.Tasks.Falco.Check do
  @shortdoc "Check our Falco overrides against the vendored upstream ruleset"

  @moduledoc """
  B-1444: catch the two things that break when the Falco ruleset moves.

  Runs in the pre-push gate. Deliberately STRUCTURAL rather than shelling to
  `falco --validate`: the falco binary is not installed on a dev machine, and
  the invariant that actually breaks is expressible in the files themselves.

  ## 1. Orphaned appends (ERROR)

  Our overrides layer onto upstream via `append: true` rather than forking it,
  which is why a ruleset refresh never conflicts textually. The one real
  breakage mode is upstream RENAMING or REMOVING a macro or rule we append to.
  Falco treats that as a hard load error at startup — good, but late: it is
  found on the host, after deploy, by a restart that then has no rules.

  This finds it at push time instead.

  ## 2. Exceptions upstream has absorbed (WARNING)

  Every local exception is liability: permanently broader than needed, and
  nobody re-reviews it. Upstream regularly adopts them — the entire 5.1.0 →
  5.2.0 delta was upstream taking our `systemd-executor` exception and scoping
  it TIGHTER than ours (B-1441). We only noticed by reading the diff by hand.

  So: every `proc.exepath` our exceptions name is checked against the vendored
  stock ruleset. A hit means upstream now reasons about that same binary and our
  clause is probably redundant.

  A warning, never an error — upstream mentioning a path is evidence to go and
  check, not proof of redundancy. Confirm against a real captured event before
  deleting anything: upstream's version may be conditioned on something ours is
  not (theirs anchors to `proc.pname=systemd`, ours did not), in which case the
  two are not equivalent and removing ours would resume the paging it fixed.

  ## Usage

      mix falco.check
  """

  use Mix.Task

  @stock "infrastructure/roles/falco/files/falco_rules.yaml"
  @overrides "infrastructure/roles/falco/templates/firecracker-host.yaml.j2"
  @version_file "infrastructure/roles/falco/files/falco_rules.version"

  @impl Mix.Task
  def run(_args) do
    with {:ok, stock} <- read(@stock),
         {:ok, overrides} <- read(@overrides) do
      errors = orphaned_appends(stock, overrides)
      warnings = absorbed_exceptions(stock, overrides)

      Enum.each(warnings, &Mix.shell().info("  \e[33mwarning\e[0m  " <> &1))
      Enum.each(errors, &Mix.shell().error("  error    " <> &1))

      if errors == [] do
        Mix.shell().info(
          "falco.check: ok — #{length(defined_names(stock))} upstream definitions, " <>
            "#{length(appending_names(overrides))} override(s) all resolve" <> version_note()
        )
      else
        Mix.raise(
          "falco.check: #{length(errors)} override(s) target a name that no longer exists " <>
            "upstream. Falco would fail to load these rules at startup."
        )
      end
    else
      {:error, path} -> Mix.raise("falco.check: cannot read #{path}")
    end
  end

  @doc """
  Names our overrides `append` onto that upstream does not define.

  Pure and public so the check itself is testable — a gate nobody tests is a
  gate that silently stops gating.
  """
  @spec orphaned_appends(String.t(), String.t()) :: [String.t()]
  def orphaned_appends(stock, overrides) do
    defined = MapSet.new(defined_names(stock))

    overrides
    |> appending_names()
    |> Enum.reject(&MapSet.member?(defined, &1))
    |> Enum.map(fn {kind, name} ->
      "#{kind} \"#{name}\" is appended to but no longer defined upstream"
    end)
  end

  @doc """
  `proc.exepath` values our exceptions name that also appear upstream.
  """
  @spec absorbed_exceptions(String.t(), String.t()) :: [String.t()]
  def absorbed_exceptions(stock, overrides) do
    overrides
    |> exepaths()
    |> Enum.filter(&String.contains?(stock, &1))
    |> Enum.map(fn path ->
      "upstream now references #{path} — our exception may be redundant. " <>
        "Compare conditions and confirm against a real event before deleting."
    end)
  end

  @doc "Every `- macro:` / `- rule:` / `- list:` name DEFINED in a ruleset."
  @spec defined_names(String.t()) :: [{String.t(), String.t()}]
  def defined_names(yaml), do: yaml |> items() |> Enum.reject(&appends?/1) |> Enum.map(&key/1)

  @doc "Every name our overrides APPEND onto (as opposed to define outright)."
  @spec appending_names(String.t()) :: [{String.t(), String.t()}]
  def appending_names(yaml), do: yaml |> items() |> Enum.filter(&appends?/1) |> Enum.map(&key/1)

  # Split on top-level list entries. Both files are machine-generated or
  # hand-written in the same flat shape, so this is reliable without a YAML
  # dependency — and a YAML parse would not make the append/define distinction
  # any clearer.
  defp items(yaml) do
    yaml
    |> String.split(~r/^- /m, trim: true)
    |> Enum.map(&("- " <> &1))
    |> Enum.filter(&Regex.match?(~r/^- (macro|rule|list):/, &1))
  end

  defp key(item) do
    [_, kind, name] = Regex.run(~r/^- (macro|rule|list):\s*(.+?)\s*$/m, item)
    {kind, name}
  end

  # `append: true`, or the newer `override:` form with `condition: append`.
  # Comments are stripped first: our own comments discuss appending at length,
  # and matching those would classify a DEFINITION as an append.
  defp appends?(item) do
    stripped = String.replace(item, ~r/^\s*#.*$/m, "")

    Regex.match?(~r/^\s*append:\s*true\s*$/m, stripped) or
      Regex.match?(~r/^\s*condition:\s*append\s*$/m, stripped)
  end

  defp exepaths(yaml) do
    yaml
    |> String.replace(~r/^\s*#.*$/m, "")
    |> then(&Regex.scan(~r/proc\.exepath\s*(?:=|startswith|contains)\s*"?(\/[\w\/.\-]+)"?/, &1))
    |> Enum.map(fn [_, path] -> path end)
    |> Enum.uniq()
  end

  defp version_note do
    case File.read(@version_file) do
      {:ok, v} -> " (vendored ruleset #{String.trim(v)})"
      _ -> ""
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, contents} -> {:ok, contents}
      {:error, _} -> {:error, path}
    end
  end
end

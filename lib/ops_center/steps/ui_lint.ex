defmodule OpsCenter.Steps.UiLint do
  @moduledoc """
  Quality gate step: the UI ratchet (B-5403).

  Pages use the shared components from `ops-center-ui` (`<.table>`,
  `<.button>`, `<.status_badge>`, `<.time>`) instead of raw markup, and no
  text is smaller than 12px. This step counts, per file under
  `lib/ops_center_web/live` and `lib/ops_center_web/components`:

  | Rule | Matches |
  |---|---|
  | `raw_table` | `<table` |
  | `raw_button` | `class="btn` |
  | `raw_badge` | `class="badge` |
  | `strftime` | `Calendar.strftime` |
  | `small_text` | `text-[0.5…]`, `text-[0.6…]`, `text-[9px]`, `text-[10px]`, `text-[11px]` |

  `.ui-lint-allow` lists today's counts, one `path rule count` per line. A
  count may go down, never up, and a file or rule not listed must be clean.
  When a count drops, the step passes and names the lines to lower;
  `scripts/quality.sh fix` lowers them (it never raises one). A file whose
  counts all reach zero leaves the list.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @allow_file ".ui-lint-allow"
  @default_roots ["lib/ops_center_web/live", "lib/ops_center_web/components"]

  @rules [
    {"raw_table", ~r/<table\b/},
    {"raw_button", ~r/class="btn\b/},
    {"raw_badge", ~r/class="badge\b/},
    {"strftime", ~r/Calendar\.strftime/},
    {"small_text", ~r/text-\[(?:0\.[56]\d*rem|9px|1[01]px)\]/}
  ]

  @impl true
  def run(opts) do
    counts = counts(opts)
    allowed = allowed(opts)

    over =
      for {key, n} <- counts, n > Map.get(allowed, key, 0), do: {key, n, Map.get(allowed, key, 0)}

    lower =
      for {key, max} <- allowed, (n = Map.get(counts, key, 0)) < max, do: {key, max, n}

    case over do
      [] ->
        %{status: :ok, output: ok_output(lower), error: nil}

      _ ->
        lines =
          for {{path, rule}, n, max} <- Enum.sort(over),
              do: "  #{path} #{rule}: #{n} (allowed #{max})"

        %{
          status: :error,
          output:
            Enum.join(
              [
                "ui_lint: raw markup went up. Use the shared components (see AGENTS.md):"
                | lines
              ],
              "\n"
            ),
          error: "ui_lint ratchet exceeded"
        }
    end
  end

  # Writes only `.ui-lint-allow` in the repo root the gate runs in (`cwd`, set
  # by the gate runner, never by a request). ui_lint_test.exs "fix lowers…".
  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def fix(opts) do
    counts = counts(opts)
    allowed = allowed(opts)

    lowered =
      for {key, max} <- allowed, into: %{} do
        {key, min(max, Map.get(counts, key, 0))}
      end

    body =
      lowered
      |> Enum.reject(fn {_key, n} -> n == 0 end)
      |> Enum.sort()
      |> Enum.map_join(fn {{path, rule}, n} -> "#{path} #{rule} #{n}\n" end)

    File.write!(allow_path(opts), header(opts) <> body)
    %{status: :ok, output: "ui_lint: lowered #{@allow_file} to the current counts", error: nil}
  end

  @doc "The current counts, `%{{path, rule} => n}`, only non-zero entries."
  @spec counts(keyword()) :: %{{String.t(), String.t()} => pos_integer()}
  # Reads only files that Path.wildcard found under the fixed roots of the
  # repo the gate runs in. ui_lint_test.exs "counts each rule per file".
  # sobelow_skip ["Traversal.FileModule"]
  def counts(opts) do
    cwd = opts[:cwd] || File.cwd!()

    for root <- Keyword.get(opts, :roots, @default_roots),
        file <- Path.wildcard(Path.join([cwd, root, "**", "*.{ex,heex}"])),
        body = File.read!(file),
        {rule, regex} <- @rules,
        (n = length(Regex.scan(regex, body))) > 0,
        into: %{} do
      {{Path.relative_to(file, cwd), rule}, n}
    end
  end

  # Reads only `.ui-lint-allow` in the gate's repo root.
  # ui_lint_test.exs "a count above the allowance fails".
  # sobelow_skip ["Traversal.FileModule"]
  defp allowed(opts) do
    case File.read(allow_path(opts)) do
      {:ok, body} ->
        for line <- String.split(body, "\n", trim: true),
            not String.starts_with?(line, "#"),
            [path, rule, n] <- [String.split(line)],
            into: %{} do
          {{path, rule}, String.to_integer(n)}
        end

      {:error, :enoent} ->
        %{}
    end
  end

  # The comment lines at the top of `.ui-lint-allow`, kept by `fix/1`.
  # ui_lint_test.exs "fix keeps the comment lines".
  # sobelow_skip ["Traversal.FileModule"]
  defp header(opts) do
    case File.read(allow_path(opts)) do
      {:ok, body} ->
        body
        |> String.split("\n")
        |> Enum.take_while(&String.starts_with?(&1, "#"))
        |> Enum.map_join(&(&1 <> "\n"))

      {:error, _} ->
        ""
    end
  end

  defp allow_path(opts), do: Path.join(opts[:cwd] || File.cwd!(), @allow_file)

  defp ok_output([]), do: "ui_lint: no raw markup above the allowance"

  defp ok_output(lower) do
    lines =
      for {{path, rule}, max, n} <- Enum.sort(lower), do: "  #{path} #{rule} #{max} -> #{n}"

    Enum.join(
      [
        "ui_lint: counts went down; lower #{@allow_file} (scripts/quality.sh fix does it):"
        | lines
      ],
      "\n"
    )
  end
end

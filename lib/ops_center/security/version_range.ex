defmodule OpsCenter.Security.VersionRange do
  @moduledoc """
  B-3232: decide whether a declared version actually falls in an advisory's
  free-text vulnerable range. The vendor check used to hand a human every
  advisory with an unbounded `>= 22.2` range, even when the pin was far above
  it. This parses only the small, unambiguous subset GitHub and OSV actually
  emit; anything else is reported as unparseable rather than guessed.
  """

  @doc """
  `{:in, :out, :unparseable}` for `version` against a list of range strings
  (e.g. `[">= 1.13.0, < 1.14.0"]`, `["< 2.0.0"]`, `["1.2.3"]`).
  """
  @spec check(String.t(), [String.t()] | nil) :: :in | :out | :unparseable
  def check(_version, nil), do: :unparseable
  def check(_version, []), do: :out

  def check(version, ranges) when is_binary(version) and is_list(ranges) do
    case parse(version) do
      {:ok, v} ->
        clauses = Enum.map(ranges, &clause/1)

        cond do
          Enum.any?(clauses, &(&1 == :unparseable)) -> :unparseable
          Enum.any?(clauses, &match_clause(v, &1)) -> :in
          true -> :out
        end

      _ ->
        :unparseable
    end
  end

  def check(_, _), do: :unparseable

  defp clause(text) when is_binary(text) do
    text
    |> String.trim()
    |> String.split(",", trim: true)
    |> Enum.map(fn part ->
      case Regex.run(~r/^(>=|<=|>|<|=)?\s*v?(\d+(?:\.\d+)*)$/i, String.trim(part)) do
        [_, op, digits] ->
          case parse(digits) do
            {:ok, tuple} -> {normalise_op(op), tuple}
            _ -> :unparseable
          end

        _ ->
          :unparseable
      end
    end)
    |> then(fn parts ->
      if Enum.any?(parts, &(&1 == :unparseable)), do: :unparseable, else: parts
    end)
  end

  defp clause(_), do: :unparseable

  defp normalise_op(""), do: "="
  defp normalise_op(op), do: op

  defp match_clause(_version, :unparseable), do: false

  defp match_clause(version, parts) when is_list(parts) do
    # Comma-separated bounds are ANDed, like GitHub's advisory ranges.
    Enum.all?(parts, fn {op, bound} -> compare(version, op, bound) end)
  end

  defp compare(v, ">=", bound), do: pad(v, bound) >= pad(bound, v)
  defp compare(v, ">", bound), do: pad(v, bound) > pad(bound, v)
  defp compare(v, "<=", bound), do: pad(v, bound) <= pad(bound, v)
  defp compare(v, "<", bound), do: pad(v, bound) < pad(bound, v)
  defp compare(v, "=", bound), do: pad(v, bound) == pad(bound, v)
  defp compare(_, _, _), do: false

  # Right-pad with zeroes: 28.5 == 28.5.0.8 is NOT true, but 22.2 is a prefix
  # bound for 22.2.0.
  defp pad(a, b) do
    n = max(length(a), length(b))
    a ++ List.duplicate(0, n - length(a))
  end

  defp parse(text) when is_binary(text) do
    case Regex.run(~r/^v?(\d+(?:\.\d+)*)$/i, String.trim(text)) do
      [_, digits] ->
        {:ok, digits |> String.split(".") |> Enum.map(&String.to_integer/1)}

      _ ->
        :error
    end
  end
end

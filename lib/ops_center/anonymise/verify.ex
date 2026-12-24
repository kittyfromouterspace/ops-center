defmodule OpsCenter.Anonymise.Verify do
  @moduledoc """
  B-5264: checks on the anonymised scratch database before it replaces
  test's data. Each query counts offending rows; any count above zero stops
  the refresh (the scratch database is then dropped).

    * every email-like text column (not truncated, not nulled) holds no
      address outside `example.invalid`;
    * a personal or free-text column kept with `keep` holds no
      email-shaped values.

  Only counts leave the database, never values. `:mysql` (default) or
  `:postgres` SQL (B-5302).
  """

  import OpsCenter.Anonymise.Sql, only: [q: 2]

  @email_regex "[[:alnum:]._%+-]+@[[:alnum:].-]+[.][[:alpha:]]{2,}"

  @email_types %{
    mysql: ~w(char varchar tinytext text mediumtext longtext),
    postgres: ~w(varchar bpchar text citext)
  }

  @spec queries(map(), :mysql | :postgres) :: [%{label: String.t(), sql: String.t()}]
  def queries(coverage, d \\ :mysql) when d in [:mysql, :postgres] do
    Enum.flat_map(coverage.columns, fn col ->
      cond do
        col.strategy in [:truncate_table, :null] ->
          []

        email_like?(col, d) ->
          [
            %{
              label: "#{col.table}.#{col.column}: addresses outside example.invalid",
              sql:
                "SELECT COUNT(*) AS n FROM #{q(col.table, d)} WHERE #{q(col.column, d)} LIKE '%@%' " <>
                  "AND #{q(col.column, d)} NOT LIKE '%@example.invalid'"
            }
          ]

        col.strategy == :keep and col.kind in [:personal, :free_text] ->
          [
            %{
              label: "#{col.table}.#{col.column}: email-shaped values kept",
              sql: "SELECT COUNT(*) AS n FROM #{q(col.table, d)} WHERE #{q(col.column, d)}#{regexp(d)}'#{@email_regex}'"
            }
          ]

        true ->
          []
      end
    end)
  end

  @doc "`:ok` when every count is zero, else the offending checks."
  @spec judge([%{label: String.t(), n: non_neg_integer()}]) :: :ok | {:error, [String.t()]}
  def judge(results) do
    case for(%{n: n} = r <- results, n > 0, do: "#{r.label}: #{n} row(s)") do
      [] -> :ok
      failures -> {:error, failures}
    end
  end

  # MySQL REGEXP; Postgres ~ (POSIX classes work in both). A Postgres json
  # column is matched as text.
  defp regexp(:mysql), do: " REGEXP "
  defp regexp(:postgres), do: "::text ~ "

  defp email_like?(%{column: c, data_type: t}, d) do
    name = String.downcase(c)

    String.downcase(t || "") in @email_types[d] and
      (String.contains?(name, "email") or String.contains?(name, "e_mail"))
  end
end

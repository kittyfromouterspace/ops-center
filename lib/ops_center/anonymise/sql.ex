defmodule OpsCenter.Anonymise.Sql do
  @moduledoc """
  B-5264: the MariaDB statements that anonymise a scratch copy of live's
  database, built from a coverage result (`Coverage.check/2`), so a
  special-category column without a rule is nulled like the design says.

  Values come from `SHA2(CONCAT(@anon_key, value))`. The executor sets
  `@anon_key` once per connection (`set_key/0`) to a fresh random key for
  each refresh, never stored: the same live value maps to the same fake
  value within one refresh (joins and unique indexes survive) and to a
  different one next time. NULL stays NULL. Strings are cut to the column's
  maximum length. Identifiers were validated by `Rules.parse/1` and are
  quoted here; fixed values are parameters.
  """

  @string ~w(char varchar tinytext text mediumtext longtext enum set)
  @numeric ~w(tinyint smallint mediumint int integer bigint decimal numeric float double real bit)
  @date ~w(date datetime timestamp)
  @fake [:fake_name, :fake_email, :fake_phone, :fake_address, :hash]

  @type plan :: %{truncates: [String.t()], updates: [{String.t(), [term()]}]}

  @doc "The statement that sets the per-refresh key; its one parameter is the key."
  def set_key, do: "SET @anon_key = ?"

  @spec plan(map()) :: {:ok, plan()} | {:error, [String.t()]}
  def plan(%{ok?: false} = coverage) do
    names = for c <- coverage.uncovered ++ coverage.refused, do: "#{c.table}.#{c.column}"
    {:error, ["coverage is not complete; not covered or refused: #{Enum.join(names, ", ")}"]}
  end

  def plan(coverage) do
    truncated =
      coverage.columns |> Enum.filter(&(&1.strategy == :truncate_table)) |> Enum.map(& &1.table)

    truncates = truncated |> Enum.uniq() |> Enum.sort() |> Enum.map(&"TRUNCATE TABLE #{q(&1)}")

    {sets, errors} =
      coverage.columns
      |> Enum.reject(&(&1.strategy in [nil, :keep, :truncate_table]))
      |> Enum.reduce({[], []}, fn col, {sets, errors} ->
        case assignment(col) do
          {:ok, set} -> {[{col.table, set} | sets], errors}
          {:error, why} -> {sets, ["#{col.table}.#{col.column}: #{why}" | errors]}
        end
      end)

    if errors == [] do
      updates =
        sets
        |> Enum.reverse()
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Enum.sort()
        |> Enum.map(fn {table, assigns} ->
          {"UPDATE #{q(table)} SET " <> Enum.map_join(assigns, ", ", &elem(&1, 0)), Enum.flat_map(assigns, &elem(&1, 1))}
        end)

      {:ok, %{truncates: truncates, updates: updates}}
    else
      {:error, Enum.reverse(errors)}
    end
  end

  defp assignment(%{strategy: :null} = col), do: {:ok, {"#{q(col.column)} = #{null_value(col)}", []}}

  defp assignment(%{strategy: {:fixed, value}} = col), do: {:ok, {"#{q(col.column)} = ?", [value]}}

  defp assignment(%{strategy: s} = col) when s in @fake do
    if type(col) == :string,
      do: {:ok, {"#{q(col.column)} = #{cut(fake(s, q(col.column)), col)}", []}},
      else: {:error, "#{s} needs a text column (this one is #{col.data_type}); use null or fixed:<value>"}
  end

  defp assignment(%{strategy: s}), do: {:error, "no SQL for strategy #{inspect(s)}"}

  defp fake(strategy, c) do
    h = "SHA2(CONCAT(@anon_key, #{c}), 256)"

    case strategy do
      :fake_email ->
        "CONCAT('user-', LEFT(#{h}, 16), '@example.invalid')"

      :fake_name ->
        "CONCAT('Name ', UPPER(LEFT(#{h}, 8)))"

      :fake_phone ->
        "CONCAT('+000', LPAD(CONV(LEFT(#{h}, 10), 16, 10) MOD 1000000000, 9, '0'))"

      :fake_address ->
        "CONCAT(CONV(LEFT(#{h}, 4), 16, 10) MOD 999 + 1, ' Example Street, Testville')"

      :hash ->
        h
    end
  end

  defp cut(expr, %{max_length: n}) when is_integer(n) and n > 0, do: "LEFT(#{expr}, #{n})"
  defp cut(expr, _), do: expr

  # NOT NULL columns get the type's empty value.
  defp null_value(%{nullable: false} = col) do
    case {type(col), String.downcase(col.data_type)} do
      {:numeric, _} -> "0"
      {:date, _} -> "'1970-01-01'"
      {_, "time"} -> "'00:00:00'"
      {_, "year"} -> "1970"
      {_, "json"} -> "'{}'"
      _ -> "''"
    end
  end

  defp null_value(_), do: "NULL"

  defp type(%{data_type: t}) do
    t = String.downcase(t || "")

    cond do
      t in @string -> :string
      t in @numeric -> :numeric
      t in @date -> :date
      true -> :other
    end
  end

  @doc "A quoted identifier (validated by Rules.parse/1; backticks doubled anyway)."
  def q(name), do: "`" <> String.replace(name, "`", "``") <> "`"
end

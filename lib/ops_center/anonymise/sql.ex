defmodule OpsCenter.Anonymise.Sql do
  @moduledoc """
  B-5264: the statements that anonymise a scratch copy of live's database,
  built from a coverage result (`Coverage.check/2`), so a special-category
  column without a rule is nulled like the design says.

  Two dialects (B-5302): `:mysql` (MySQL/MariaDB, the default) and
  `:postgres`. Values come from a SHA-256 of a per-refresh key and the value:
  `SHA2(CONCAT(@anon_key, value), 256)` on MySQL, with `@anon_key` set once per
  connection, and `encode(sha256(convert_to(current_setting('anon.key') ||
  value::text, 'UTF8')), 'hex')` on Postgres, with `anon.key` set for the
  session. `set_key/1` gives the statement (`PostgresRefresh` writes the
  equivalent `SET anon.key = '…'` into its script); the executor sets a
  fresh random key first, never stored. The same live value maps to the same fake
  value within one refresh (joins and unique indexes survive) and to a
  different one next time. NULL stays NULL. Strings are cut to the column's
  maximum length. Identifiers were validated by `Rules.parse/1` and are
  quoted here; fixed values are parameters (`?` on MySQL, `$1..$n` per
  statement on Postgres).
  """

  @strings %{
    mysql: ~w(char varchar tinytext text mediumtext longtext enum set),
    postgres: ~w(varchar bpchar text citext name)
  }
  @numerics %{
    mysql: ~w(tinyint smallint mediumint int integer bigint decimal numeric float double real bit),
    postgres: ~w(int2 int4 int8 numeric float4 float8 money oid)
  }
  @dates %{
    mysql: ~w(date datetime timestamp),
    postgres: ~w(date timestamp timestamptz)
  }
  @fake [:fake_name, :fake_email, :fake_phone, :fake_address, :hash]

  @type dialect :: :mysql | :postgres
  @type plan :: %{truncates: [String.t()], updates: [{String.t(), [term()]}]}

  @doc "The statement that sets the per-refresh key; its one parameter is the key."
  @spec set_key(dialect()) :: String.t()
  def set_key(dialect \\ :mysql)
  def set_key(:mysql), do: "SET @anon_key = ?"
  def set_key(:postgres), do: "SELECT set_config('anon.key', $1, false)"

  @spec plan(map(), dialect()) :: {:ok, plan()} | {:error, [String.t()]}
  def plan(coverage, dialect \\ :mysql)

  def plan(%{ok?: false} = coverage, _dialect) do
    names = for c <- coverage.uncovered ++ coverage.refused, do: "#{c.table}.#{c.column}"
    {:error, ["coverage is not complete; not covered or refused: #{Enum.join(names, ", ")}"]}
  end

  def plan(coverage, dialect) when dialect in [:mysql, :postgres] do
    truncated =
      coverage.columns |> Enum.filter(&(&1.strategy == :truncate_table)) |> Enum.map(& &1.table)

    truncates =
      truncated |> Enum.uniq() |> Enum.sort() |> Enum.map(&"TRUNCATE TABLE #{q(&1, dialect)}")

    {sets, errors} =
      coverage.columns
      |> Enum.reject(&(&1.strategy in [nil, :keep, :truncate_table]))
      |> Enum.reduce({[], []}, fn col, {sets, errors} ->
        case assignment(col, dialect) do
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
        |> Enum.map(fn {table, assigns} -> update(table, assigns, dialect) end)

      {:ok, %{truncates: truncates, updates: updates}}
    else
      {:error, Enum.reverse(errors)}
    end
  end

  # An assignment is {sql, params}; a parameter is written `?` here and
  # numbered for Postgres once the whole statement is known.
  defp update(table, assigns, dialect) do
    sql = "UPDATE #{q(table, dialect)} SET " <> Enum.map_join(assigns, ", ", &elem(&1, 0))
    params = Enum.flat_map(assigns, &elem(&1, 1))
    {number_params(sql, dialect), params}
  end

  defp number_params(sql, :mysql), do: sql

  defp number_params(sql, :postgres) do
    # Only our own placeholders are `?`: identifiers are validated by
    # Rules.parse/1 to [A-Za-z0-9_] and the SQL around them is fixed text.
    sql
    |> String.split("?")
    |> Enum.with_index()
    |> Enum.map_join(fn
      {part, 0} -> part
      {part, i} -> "$#{i}" <> part
    end)
  end

  defp assignment(%{strategy: :null} = col, d), do: {:ok, {"#{q(col.column, d)} = #{null_value(col, d)}", []}}

  defp assignment(%{strategy: {:fixed, value}} = col, d), do: {:ok, {"#{q(col.column, d)} = ?", [value]}}

  defp assignment(%{strategy: s} = col, d) when s in @fake do
    if type(col, d) == :string,
      do: {:ok, {"#{q(col.column, d)} = #{cut(fake(s, q(col.column, d), d), col)}", []}},
      else: {:error, "#{s} needs a text column (this one is #{col.data_type}); use null or fixed:<value>"}
  end

  defp assignment(%{strategy: s}, _d), do: {:error, "no SQL for strategy #{inspect(s)}"}

  defp fake(strategy, c, :mysql) do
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

  # NULL || 'x' is NULL on Postgres, so NULL stays NULL here too.
  defp fake(strategy, c, :postgres) do
    h = "encode(sha256(convert_to(current_setting('anon.key') || #{c}::text, 'UTF8')), 'hex')"
    # the first n hex digits as a number (no CONV on Postgres)
    num = fn n -> "(('x' || lpad(left(#{h}, #{n}), 16, '0'))::bit(64)::bigint)" end

    case strategy do
      :fake_email ->
        "'user-' || left(#{h}, 16) || '@example.invalid'"

      :fake_name ->
        "'Name ' || upper(left(#{h}, 8))"

      :fake_phone ->
        "'+000' || lpad((#{num.(10)} % 1000000000)::text, 9, '0')"

      :fake_address ->
        "((#{num.(4)} % 999) + 1)::text || ' Example Street, Testville'"

      :hash ->
        h
    end
  end

  defp cut(expr, %{max_length: n}) when is_integer(n) and n > 0, do: "LEFT(#{expr}, #{n})"
  defp cut(expr, _), do: expr

  # NOT NULL columns get the type's empty value.
  defp null_value(%{nullable: false} = col, d) do
    case {type(col, d), String.downcase(col.data_type)} do
      {:numeric, _} -> "0"
      {:date, _} -> "'1970-01-01'"
      {_, t} when t in ["time", "timetz"] -> "'00:00:00'"
      {_, "year"} -> "1970"
      {_, t} when t in ["json", "jsonb"] -> "'{}'"
      {_, "bool"} -> "false"
      {_, "uuid"} -> "'00000000-0000-0000-0000-000000000000'"
      _ -> "''"
    end
  end

  defp null_value(_, _), do: "NULL"

  defp type(%{data_type: t}, d) do
    t = String.downcase(t || "")

    cond do
      t in @strings[d] -> :string
      t in @numerics[d] -> :numeric
      t in @dates[d] -> :date
      true -> :other
    end
  end

  @doc "A quoted identifier (validated by Rules.parse/1; quote characters doubled anyway)."
  @spec q(String.t(), dialect()) :: String.t()
  def q(name, dialect \\ :mysql)
  def q(name, :mysql), do: "`" <> String.replace(name, "`", "``") <> "`"
  def q(name, :postgres), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")

  @doc "The type names a dialect treats as text (for the verify checks)."
  @spec string_types(dialect()) :: [String.t()]
  def string_types(dialect), do: @strings[dialect]
end

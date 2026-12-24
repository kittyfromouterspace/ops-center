defmodule OpsCenter.Anonymise.Rules do
  @moduledoc """
  B-5263: the anonymisation rules of an app, `.opscenter/anonymise.yml` in its
  repo, next to its migrations (B-5259 design):

      version: 1
      tables:
        users:
          email: fake_email
          password_hash: "fixed:<known test hash>"
          notes: "null"
        sessions: truncate_table

  Column strategies: `keep`, `null`, `fake_name`, `fake_email`, `fake_phone`,
  `fake_address`, `hash`, `fixed:<value>`. A table's value `truncate_table`
  empties it. `parse/1` names every error rather than stopping at the first.
  """

  @strategies %{
    "keep" => :keep,
    "null" => :null,
    "fake_name" => :fake_name,
    "fake_email" => :fake_email,
    "fake_phone" => :fake_phone,
    "fake_address" => :fake_address,
    "hash" => :hash
  }

  # Table and column names reach SQL at refresh time (B-5264): plain
  # identifiers only.
  @ident ~r/\A[A-Za-z_][A-Za-z0-9_$]{0,63}\z/

  @type strategy ::
          :keep
          | :null
          | :fake_name
          | :fake_email
          | :fake_phone
          | :fake_address
          | :hash
          | {:fixed, String.t()}
  @type t :: %{columns: %{{String.t(), String.t()} => strategy()}, truncate: MapSet.t(String.t())}

  @doc "The strategy names, for docs and the UI."
  def strategy_names, do: Map.keys(@strategies) ++ ["fixed:<value>", "truncate_table"]

  @spec parse(String.t()) :: {:ok, t()} | {:error, [String.t()]}
  def parse(yaml) when is_binary(yaml) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, %{"version" => 1, "tables" => tables}} when is_map(tables) ->
        build(tables)

      {:ok, %{"version" => 1, "tables" => nil}} ->
        build(%{})

      {:ok, %{"version" => v}} when v != 1 ->
        {:error, ["version: only version 1 is known (got #{inspect(v)})"]}

      {:ok, %{} = doc} when not is_map_key(doc, "version") ->
        {:error, ["version: missing (write `version: 1`)"]}

      {:ok, _} ->
        {:error, ["the file must be a map with `version: 1` and `tables:`"]}

      {:error, error} ->
        {:error, ["not valid YAML: #{yaml_error(error)}"]}
    end
  end

  @doc "A short stable digest of the rules text, recorded with each refresh."
  @spec digest(String.t()) :: String.t()
  def digest(yaml), do: :sha256 |> :crypto.hash(yaml) |> Base.encode16(case: :lower) |> String.slice(0, 16)

  defp build(tables) do
    {rules, errors} =
      Enum.reduce(Enum.sort(tables), {%{columns: %{}, truncate: MapSet.new()}, []}, fn {table, spec}, acc ->
        table(to_string(table), spec, acc)
      end)

    if errors == [], do: {:ok, rules}, else: {:error, Enum.reverse(errors)}
  end

  defp table(table, spec, {rules, errors}) do
    cond do
      not ident?(table) ->
        {rules, ["#{inspect(table)}: not a plain table name" | errors]}

      spec == "truncate_table" ->
        {%{rules | truncate: MapSet.put(rules.truncate, table)}, errors}

      is_map(spec) ->
        Enum.reduce(Enum.sort(spec), {rules, errors}, fn {column, value}, acc ->
          column(table, to_string(column), value, acc)
        end)

      true ->
        {rules,
         [
           "#{table}: a table takes column rules or `truncate_table` (got #{inspect(spec)})"
           | errors
         ]}
    end
  end

  defp column(table, column, value, {rules, errors}) do
    if ident?(column) do
      case strategy(value) do
        {:ok, s} -> {%{rules | columns: Map.put(rules.columns, {table, column}, s)}, errors}
        {:error, why} -> {rules, ["#{table}.#{column}: #{why}" | errors]}
      end
    else
      {rules, ["#{table}.#{inspect(column)}: not a plain column name" | errors]}
    end
  end

  # An unquoted YAML `null` or `~` arrives as nil: the null strategy.
  defp strategy(nil), do: {:ok, :null}

  defp strategy("fixed:" <> value) when value != "", do: {:ok, {:fixed, value}}
  defp strategy("fixed:"), do: {:error, "fixed: needs a value (fixed:<value>)"}

  defp strategy(value) when is_binary(value) do
    case Map.fetch(@strategies, value) do
      {:ok, s} ->
        {:ok, s}

      :error ->
        {:error, "unknown strategy #{inspect(value)} (known: #{Enum.join(strategy_names(), ", ")})"}
    end
  end

  defp strategy(value), do: {:error, "unknown strategy #{inspect(value)}"}

  defp ident?(name), do: Regex.match?(@ident, name)

  defp yaml_error(%{message: m}), do: m
  defp yaml_error(other), do: inspect(other)
end

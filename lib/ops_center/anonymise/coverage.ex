defmodule OpsCenter.Anonymise.Coverage do
  @moduledoc """
  B-5263: does every column that may hold personal data have a rule? Fail
  closed (B-5259 design):

    * a `:personal` or `:free_text` column without a rule is **uncovered**;
    * a `:special` column without a rule **defaults to null**, and `keep` on
      one is **refused**;
    * a truncated table covers all its columns;
    * rules naming tables or columns the schema doesn't have are **stale**
      (a warning: an old rule after a dropped column).

  `ok?` is true when nothing is uncovered or refused.
  """

  alias OpsCenter.Anonymise.Classifier

  @type column :: %{table: String.t(), column: String.t(), data_type: String.t()}

  @spec check([column()], OpsCenter.Anonymise.Rules.t()) :: map()
  def check(schema, rules) do
    columns = Enum.map(schema, &judge(&1, rules))

    uncovered =
      for c <- columns, c.verdict == :uncovered, do: Map.take(c, [:table, :column, :kind])

    refused = for c <- columns, c.verdict == :refused, do: Map.take(c, [:table, :column, :kind])

    defaulted =
      for c <- columns,
          c.verdict == :defaulted,
          do: Map.take(c, [:table, :column, :strategy, :kind])

    %{
      ok?: uncovered == [] and refused == [],
      columns: columns,
      uncovered: uncovered,
      refused: refused,
      defaulted: defaulted,
      stale: stale(schema, rules)
    }
  end

  defp judge(col, rules) do
    kind = Classifier.classify(col)
    truncated? = MapSet.member?(rules.truncate, col.table)
    rule = Map.get(rules.columns, {col.table, col.column})

    {strategy, verdict} =
      cond do
        truncated? -> {:truncate_table, :covered}
        kind == :special and rule == :keep -> {:keep, :refused}
        kind == :special and rule == nil -> {:null, :defaulted}
        rule != nil -> {rule, :covered}
        kind in [:personal, :free_text] -> {nil, :uncovered}
        true -> {:keep, :not_personal}
      end

    Map.merge(col, %{kind: kind, strategy: strategy, verdict: verdict})
  end

  defp stale(schema, rules) do
    tables = MapSet.new(schema, & &1.table)
    columns = MapSet.new(schema, &{&1.table, &1.column})

    gone_tables = for t <- rules.truncate, not MapSet.member?(tables, t), do: t

    gone_columns =
      for {{t, c}, _} <- rules.columns, not MapSet.member?(columns, {t, c}), do: "#{t}.#{c}"

    Enum.sort(gone_tables) ++ Enum.sort(gone_columns)
  end
end

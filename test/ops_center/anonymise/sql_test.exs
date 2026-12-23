defmodule OpsCenter.Anonymise.SqlTest do
  @moduledoc """
  B-5264: the statements that anonymise the scratch database, from the
  coverage result (so special-category defaults are applied too), and the
  checks run before the swap.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Anonymise.Coverage
  alias OpsCenter.Anonymise.Rules
  alias OpsCenter.Anonymise.Sql
  alias OpsCenter.Anonymise.Verify

  defp col(t, c, type, opts \\ []),
    do: %{table: t, column: c, data_type: type, nullable: Keyword.get(opts, :nullable, true), max_length: opts[:max]}

  defp coverage(cols, yaml) do
    {:ok, rules} = Rules.parse(yaml)
    Coverage.check(cols, rules)
  end

  defp cols,
    do: [
      col("users", "id", "bigint"),
      col("users", "email", "varchar", max: 191, nullable: false),
      col("users", "name", "varchar", max: 10),
      col("users", "phone", "varchar", max: 32),
      col("users", "password", "varchar", max: 255, nullable: false),
      col("users", "notes", "text"),
      col("users", "allergies", "varchar", max: 255, nullable: false),
      col("users", "newsletter", "tinyint"),
      col("sessions", "id", "varchar", max: 40),
      col("sessions", "ip_address", "varchar", max: 45)
    ]

  @yaml """
  version: 1
  tables:
    users:
      email: fake_email
      name: fake_name
      phone: fake_phone
      password: "fixed:$2y$10$known"
      notes: "null"
      newsletter: keep
    sessions: truncate_table
  """

  describe "plan/1" do
    test "truncates first, then one UPDATE per table with every rule" do
      assert {:ok, plan} = Sql.plan(coverage(cols(), @yaml))

      assert plan.truncates == ["TRUNCATE TABLE `sessions`"]
      assert [{update, params}] = plan.updates

      assert update =~ ~r/\AUPDATE `users` SET /

      assert update =~
               "`email` = LEFT(CONCAT('user-', LEFT(SHA2(CONCAT(@anon_key, `email`), 256), 16), '@example.invalid'), 191)"

      assert update =~
               "`name` = LEFT(CONCAT('Name ', UPPER(LEFT(SHA2(CONCAT(@anon_key, `name`), 256), 8))), 10)"

      assert update =~ "`phone` = "
      assert update =~ "`password` = ?"
      assert update =~ "`notes` = NULL"
      refute update =~ "`newsletter`"
      refute update =~ "`id`"
      assert params == ["$2y$10$known"]
    end

    test "a special-category column without a rule is nulled; NOT NULL gets the empty value" do
      {:ok, plan} = Sql.plan(coverage(cols(), @yaml))
      [{update, _}] = plan.updates
      assert update =~ "`allergies` = ''"
    end

    test "incomplete coverage is refused" do
      assert {:error, [msg | _]} = Sql.plan(coverage(cols(), "version: 1\ntables: {}\n"))
      assert msg =~ "not covered"
    end

    test "a strategy the column type can't take is refused" do
      cols = [col("orders", "customer_ref", "int"), col("orders", "placed_on", "date")]
      yaml = "version: 1\ntables:\n  orders:\n    customer_ref: hash\n    placed_on: fake_name\n"

      assert {:error, errors} = Sql.plan(coverage(cols, yaml))
      assert Enum.any?(errors, &(&1 =~ "orders.customer_ref"))
      assert Enum.any?(errors, &(&1 =~ "orders.placed_on"))
    end

    test "null on NOT NULL numbers, dates and json gets that type's empty value" do
      cols = [
        col("t", "health_score", "int", nullable: false),
        col("t", "health_checked", "date", nullable: false),
        col("t", "health_data", "json", nullable: false)
      ]

      {:ok, %{updates: [{sql, []}]}} = Sql.plan(coverage(cols, "version: 1\ntables: {}\n"))
      assert sql =~ "`health_score` = 0"
      assert sql =~ "`health_checked` = '1970-01-01'"
      assert sql =~ "`health_data` = '{}'"
    end

    test "the key statement takes the per-refresh key as a parameter" do
      assert Sql.set_key() == "SET @anon_key = ?"
    end
  end

  describe "Verify" do
    test "queries count leftover real addresses and email-shaped kept values" do
      queries = Verify.queries(coverage(cols(), @yaml))
      labels = Enum.map(queries, & &1.label)

      assert "users.email: addresses outside example.invalid" in labels
      assert Enum.all?(queries, &(&1.sql =~ ~r/\ASELECT COUNT\(\*\) AS n FROM `/))
    end

    test "a kept free-text column is checked for email-shaped values" do
      cov =
        coverage(
          [col("posts", "body", "text")],
          "version: 1\ntables:\n  posts:\n    body: keep\n"
        )

      assert [%{label: "posts.body: email-shaped values kept", sql: sql}] = Verify.queries(cov)
      assert sql =~ "REGEXP"
    end

    test "judge: all zero is ok; anything else names the column" do
      assert :ok = Verify.judge([%{label: "users.email: x", n: 0}])

      assert {:error, [msg]} =
               Verify.judge([%{label: "users.email: x", n: 0}, %{label: "posts.body: y", n: 3}])

      assert msg =~ "posts.body"
      assert msg =~ "3"
    end
  end
end

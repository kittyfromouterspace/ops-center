defmodule OpsCenter.Anonymise.CoverageTest do
  @moduledoc """
  B-5263: classifying columns and checking that every personal, free-text
  and special-category column has a rule. Fail closed.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Anonymise.Classifier
  alias OpsCenter.Anonymise.Coverage
  alias OpsCenter.Anonymise.Rules

  defp col(table, column, type \\ "varchar"), do: %{table: table, column: column, data_type: type}

  describe "Classifier" do
    test "special-category columns" do
      for name <-
            ~w(health_notes medical_conditions allergies dietary_needs diet religion faith ethnicity
                     sexual_orientation trade_union biometric_hash genetic_marker disability) do
        assert Classifier.classify(col("people", name)) == :special, name
      end
    end

    test "personal columns" do
      for name <-
            ~w(first_name last_name full_name email email_address phone mobile street address
                     postcode zip birth_date date_of_birth dob iban tax_code codice_fiscale fiscal_code
                     passport_number id_card ip_address last_login_ip notes comment) do
        assert Classifier.classify(col("people", name)) == :personal, name
      end
    end

    test "free text by type; ids, counts and flags are other" do
      assert Classifier.classify(col("posts", "body", "text")) == :free_text
      assert Classifier.classify(col("posts", "meta", "json")) == :free_text
      assert Classifier.classify(col("posts", "excerpt", "longtext")) == :free_text
      # B-5302: Postgres udt names
      assert Classifier.classify(col("posts", "summary", "citext")) == :free_text
      assert Classifier.classify(col("posts", "attrs", "jsonb")) == :free_text

      for {name, type} <- [
            {"id", "bigint"},
            {"user_id", "bigint"},
            {"created_at", "timestamp"},
            {"status", "varchar"},
            {"total_cents", "int"},
            {"is_admin", "tinyint"},
            {"filename", "varchar"},
            {"username_changed_at", "timestamp"}
          ] do
        assert Classifier.classify(col("posts", name, type)) == :other, name
      end
    end

    test "special wins over personal, personal over free text" do
      assert Classifier.classify(col("people", "health_comment", "text")) == :special
      assert Classifier.classify(col("people", "email", "text")) == :personal
    end
  end

  describe "Coverage.check/2" do
    defp rules(yaml), do: yaml |> Rules.parse() |> elem(1)

    defp schema,
      do: [
        col("users", "id", "bigint"),
        col("users", "email"),
        col("users", "name"),
        col("users", "bio", "text"),
        col("users", "dietary_needs"),
        col("users", "created_at", "timestamp"),
        col("sessions", "id", "varchar"),
        col("sessions", "ip_address"),
        col("sessions", "payload", "longtext")
      ]

    test "uncovered personal and free-text columns fail" do
      result =
        Coverage.check(schema(), rules("version: 1\ntables:\n  users:\n    email: fake_email\n"))

      refute result.ok?
      uncovered = Enum.map(result.uncovered, &{&1.table, &1.column})
      assert {"users", "name"} in uncovered
      assert {"users", "bio"} in uncovered
      assert {"sessions", "ip_address"} in uncovered
      refute {"users", "email"} in uncovered
      refute {"users", "id"} in uncovered
    end

    test "a special-category column without a rule defaults to null" do
      result = Coverage.check(schema(), rules("version: 1\ntables: {}\n"))

      assert %{table: "users", column: "dietary_needs", strategy: :null, kind: :special} in result.defaulted

      refute Enum.any?(result.uncovered, &(&1.column == "dietary_needs"))
    end

    test "keep on a special-category column is refused" do
      result =
        Coverage.check(
          schema(),
          rules("version: 1\ntables:\n  users:\n    dietary_needs: keep\n")
        )

      refute result.ok?
      assert [%{table: "users", column: "dietary_needs"}] = result.refused
    end

    test "a truncated table covers all its columns; full coverage is ok" do
      yaml = """
      version: 1
      tables:
        users:
          email: fake_email
          name: fake_name
          bio: "null"
        sessions: truncate_table
        old_table: truncate_table
      """

      result = Coverage.check(schema(), rules(yaml))
      assert result.ok?, inspect(result)
      assert result.uncovered == []
      assert result.stale == ["old_table"]
    end

    test "rules for columns the schema lacks are stale, not failures" do
      yaml = "version: 1\ntables:\n  users:\n    email: fake_email\n    gone: fake_name\n"
      result = Coverage.check(schema(), rules(yaml))
      assert "users.gone" in result.stale
    end

    test "every column carries its effective strategy" do
      result =
        Coverage.check(schema(), rules("version: 1\ntables:\n  users:\n    email: fake_email\n"))

      email = Enum.find(result.columns, &(&1.column == "email"))
      assert %{kind: :personal, strategy: :fake_email} = email
      id = Enum.find(result.columns, &(&1.table == "users" and &1.column == "id"))
      assert %{kind: :other, strategy: :keep} = id
    end
  end
end

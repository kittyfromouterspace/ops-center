defmodule OpsCenter.Anonymise.RulesTest do
  @moduledoc "B-5263: parsing .opscenter/anonymise.yml."
  use ExUnit.Case, async: true

  alias OpsCenter.Anonymise.Rules

  test "parses column strategies and whole-table truncation" do
    yaml = """
    version: 1
    tables:
      users:
        email: fake_email
        name: fake_name
        password_hash: "fixed:$2y$10$known"
        notes: "null"
        newsletter: keep
        customer_ref: hash
      sessions: truncate_table
    """

    assert {:ok, rules} = Rules.parse(yaml)
    assert rules.columns[{"users", "email"}] == :fake_email
    assert rules.columns[{"users", "password_hash"}] == {:fixed, "$2y$10$known"}
    assert rules.columns[{"users", "notes"}] == :null
    assert rules.columns[{"users", "newsletter"}] == :keep
    assert rules.columns[{"users", "customer_ref"}] == :hash
    assert MapSet.member?(rules.truncate, "sessions")
  end

  test "a YAML null (unquoted null or ~) means the null strategy" do
    assert {:ok, rules} =
             Rules.parse("version: 1\ntables:\n  users:\n    notes: null\n    bio: ~\n")

    assert rules.columns[{"users", "notes"}] == :null
    assert rules.columns[{"users", "bio"}] == :null
  end

  test "every error is named" do
    yaml = """
    version: 1
    tables:
      users:
        email: scramble
        "bad name": keep
      "drop table": truncate_table
      orders: keep
    """

    assert {:error, errors} = Rules.parse(yaml)
    assert Enum.any?(errors, &(&1 =~ "users.email" and &1 =~ "scramble"))
    assert Enum.any?(errors, &(&1 =~ "bad name"))
    assert Enum.any?(errors, &(&1 =~ "drop table"))
    assert Enum.any?(errors, &(&1 =~ "orders"))
  end

  test "a wrong version, shape or invalid YAML is refused" do
    assert {:error, [msg]} = Rules.parse("version: 2\ntables: {}\n")
    assert msg =~ "version"
    assert {:error, _} = Rules.parse("- just\n- a list\n")
    assert {:error, [msg]} = Rules.parse("tables: [unclosed")
    assert msg =~ "YAML"
    assert {:ok, %{columns: c}} = Rules.parse("version: 1\ntables: {}\n")
    assert c == %{}
  end

  test "fixed: needs a value" do
    assert {:error, [msg]} = Rules.parse("version: 1\ntables:\n  users:\n    pw: \"fixed:\"\n")
    assert msg =~ "users.pw"
  end

  test "hash of the rules is stable and changes with them" do
    a = "version: 1\ntables:\n  users:\n    email: fake_email\n"
    b = "version: 1\ntables:\n  users:\n    email: hash\n"
    assert Rules.digest(a) == Rules.digest(a)
    refute Rules.digest(a) == Rules.digest(b)
  end
end

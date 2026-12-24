defmodule OpsCenter.Anonymise.SqlPostgresTest do
  @moduledoc """
  B-5302: the Postgres dialect of the anonymisation statements and checks.
  The statements run against the test database (temporary tables inside the
  sandbox transaction), so the SQL is checked by a real Postgres, not by
  string matching alone.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Anonymise.Coverage
  alias OpsCenter.Anonymise.Rules
  alias OpsCenter.Anonymise.Sql
  alias OpsCenter.Anonymise.Verify
  alias OpsCenter.Repo

  defp col(t, c, type, opts \\ []),
    do: %{table: t, column: c, data_type: type, nullable: Keyword.get(opts, :nullable, true), max_length: opts[:max]}

  defp coverage(cols, yaml) do
    {:ok, rules} = Rules.parse(yaml)
    Coverage.check(cols, rules)
  end

  # udt_name types, as information_schema.columns gives them on Postgres.
  defp cols,
    do: [
      col("users", "id", "int8", nullable: false),
      col("users", "email", "varchar", max: 191, nullable: false),
      col("users", "name", "varchar", max: 10),
      col("users", "phone", "varchar", max: 32),
      col("users", "address", "text"),
      col("users", "password", "varchar", max: 255, nullable: false),
      col("users", "notes", "text"),
      col("users", "allergies", "varchar", max: 255, nullable: false),
      col("users", "birthdate", "date", nullable: false),
      col("users", "newsletter", "bool"),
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
      address: fake_address
      password: "fixed:it's $2y$10$known"
      notes: "null"
      birthdate: "null"
      newsletter: keep
    sessions: truncate_table
  """

  defp create_tables! do
    Repo.query!("""
    CREATE TEMP TABLE users (
      id bigint NOT NULL, email varchar(191) NOT NULL, name varchar(10),
      phone varchar(32), address text, password varchar(255) NOT NULL,
      notes text, allergies varchar(255) NOT NULL, birthdate date NOT NULL,
      newsletter boolean)
    """)

    Repo.query!("CREATE TEMP TABLE sessions (id varchar(40), ip_address varchar(45))")

    Repo.query!("""
    INSERT INTO users VALUES
      (1, 'anna@real.example', 'Anna Rossi', '+39 333 1234567', 'Via Roma 1', 'secret', 'call her', 'peanuts', '1980-01-02', true),
      (2, 'ben@real.example', NULL, NULL, NULL, 'secret', NULL, 'none', '1990-03-04', false),
      (3, 'anna@real.example', 'Anna Rossi', '+39 333 1234567', 'Via Roma 1', 'secret', 'x', 'gluten', '1970-05-06', NULL)
    """)

    Repo.query!("INSERT INTO sessions VALUES ('s1', '10.0.0.1')")
  end

  defp run_plan!(plan, key) do
    Repo.query!(Sql.set_key(:postgres), [key])
    Enum.each(plan.truncates, &Repo.query!/1)
    Enum.each(plan.updates, fn {sql, params} -> Repo.query!(sql, params) end)
  end

  defp users,
    do:
      Repo.query!(
        "SELECT id, email, name, phone, address, password, notes, allergies, birthdate, newsletter FROM users ORDER BY id"
      ).rows

  describe "plan/2 for :postgres" do
    test "quotes identifiers with double quotes and numbers parameters per statement" do
      assert {:ok, plan} = Sql.plan(coverage(cols(), @yaml), :postgres)

      assert plan.truncates == [~s(TRUNCATE TABLE "sessions")]
      assert [{update, params}] = plan.updates
      assert update =~ ~r/\AUPDATE "users" SET /
      assert update =~ ~s("password" = $1)
      refute update =~ "`"
      refute update =~ "@anon_key"
      assert params == ["it's $2y$10$known"]
    end

    test "runs on Postgres: fake values, NULL kept, lengths cut, special data nulled, keep untouched" do
      create_tables!()
      assert {:ok, plan} = Sql.plan(coverage(cols(), @yaml), :postgres)
      run_plan!(plan, "k1")

      assert Repo.query!("SELECT count(*) FROM sessions").rows == [[0]]

      [
        [1, e1, n1, p1, a1, pw, notes1, al1, bd1, nl1],
        [2, e2, n2, p2, a2, _, _, al2, bd2, nl2],
        [3, e3, n3 | _]
      ] = users()

      assert e1 =~ ~r/\Auser-[0-9a-f]{16}@example\.invalid\z/
      assert e2 =~ ~r/\Auser-[0-9a-f]{16}@example\.invalid\z/
      assert e1 != e2
      # the same live value maps to the same fake within one key
      assert e3 == e1
      assert n3 == n1

      assert String.starts_with?(n1, "Name ")
      assert String.length(n1) <= 10
      assert p1 =~ ~r/\A\+000\d{9}\z/
      assert a1 =~ ~r/\A\d{1,3} Example Street, Testville\z/
      assert pw == "it's $2y$10$known"
      assert notes1 == nil

      # NULL stays NULL
      assert {n2, p2, a2} == {nil, nil, nil}

      # special category without a rule: NOT NULL text gets ''
      assert {al1, al2} == {"", ""}
      # NOT NULL date nulled to the epoch
      assert bd1 == ~D[1970-01-01] and bd2 == ~D[1970-01-01]
      # keep
      assert {nl1, nl2} == {true, false}
    end

    test "a different key gives different fakes" do
      create_tables!()
      {:ok, plan} = Sql.plan(coverage(cols(), @yaml), :postgres)
      run_plan!(plan, "k1")
      [[_, first | _] | _] = users()

      Repo.query!("UPDATE users SET email = 'anna@real.example' WHERE id = 1")
      run_plan!(plan, "k2")
      [[_, second | _] | _] = users()

      assert first != second
    end

    test "fake strategies need a text column" do
      cols = [col("users", "email", "int4")]
      yaml = "version: 1\ntables:\n  users:\n    email: fake_email\n"

      assert {:error, [msg]} = Sql.plan(coverage(cols, yaml), :postgres)
      assert msg =~ "needs a text column"
    end
  end

  describe "Verify.queries/2 for :postgres" do
    test "runs on Postgres and counts what is left" do
      create_tables!()

      cols = [
        col("users", "email", "varchar", max: 191, nullable: false),
        col("users", "notes", "text")
      ]

      yaml = "version: 1\ntables:\n  users:\n    email: keep\n    notes: keep\n"
      queries = Verify.queries(coverage(cols, yaml), :postgres)

      assert length(queries) == 2

      counts =
        for q <- queries do
          refute q.sql =~ "`"
          [[n]] = Repo.query!(q.sql).rows
          %{label: q.label, n: n}
        end

      # three real addresses kept in email; notes hold none
      assert Enum.map(counts, & &1.n) == [3, 0]
      assert {:error, [_]} = Verify.judge(counts)
    end
  end

  describe "the MySQL dialect is unchanged" do
    test "plan/1 and set_key/0 still produce MySQL" do
      {:ok, plan} = Sql.plan(coverage(cols(), @yaml))
      assert plan.truncates == ["TRUNCATE TABLE `sessions`"]
      assert Sql.set_key() == "SET @anon_key = ?"
      assert Sql.set_key(:mysql) == "SET @anon_key = ?"
    end
  end
end

defmodule OpsCenter.Infrastructure.PostgresRefreshTest do
  @moduledoc """
  B-5302: the Postgres primitives of a refresh, run as `postgres` on the
  Patroni leader. A fake runner records every step and answers it, so the
  order, the SQL and the refusals are pinned without a server; the shell
  rendering of a step is checked on its own.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.PostgresRefresh, as: PG

  @host "leader-host"

  # Answers by matching the step; records every step to the test process.
  defp runner(answers \\ []) do
    test = self()

    fn host, step ->
      send(test, {:step, host, step})

      Enum.find_value(answers, {:ok, ""}, fn {match, answer} ->
        if match.(step), do: answer
      end)
    end
  end

  setup do
    prev = Application.get_env(:ops_center, PG)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, PG, prev),
        else: Application.delete_env(:ops_center, PG)
    end)

    :ok
  end

  defp use_runner(r, extra \\ []), do: Application.put_env(:ops_center, PG, [runner: r] ++ extra)

  defp steps do
    receive do
      {:step, host, step} -> [{host, step} | steps()]
    after
      0 -> []
    end
  end

  defp sql?(fragment), do: fn s -> s.tool == :psql and String.contains?(s.sql, fragment) end

  test "the dialect is :postgres" do
    assert PG.dialect() == :postgres
  end

  describe "home_server/1 and source_server/1" do
    test "both are the leader's host" do
      use_runner(runner(), leader: fn -> {:ok, @host} end)
      assert PG.home_server(%{slug: "t"}) == {:ok, @host}
      assert PG.source_server(%{slug: "l", target_servers: ["a"]}) == {:ok, @host}
    end

    test "no leader is an error" do
      use_runner(runner(), leader: fn -> {:error, :no_quorum} end)
      assert PG.home_server(%{slug: "t"}) == {:error, :no_quorum}
    end

    test "the leader comes from the majority-confirmed cluster view" do
      cluster = %{
        leader_view: true,
        members: [
          %{"member" => "server2", "host" => "10.0.0.2", "leader" => false},
          %{"member" => "server1", "host" => "10.0.0.1", "leader" => true}
        ]
      }

      assert PG.leader_host({:ok, cluster}) == {:ok, "10.0.0.1"}

      assert PG.leader_host({:ok, %{cluster | leader_view: false}}) ==
               {:error, :no_confirmed_leader}

      assert PG.leader_host({:error, :unreachable}) == {:error, :unreachable}
    end
  end

  describe "identifiers" do
    test "a database name outside [A-Za-z0-9_] never reaches a step" do
      use_runner(runner())

      for bad <- ["x;drop", "a b", "", "x\"y", String.duplicate("a", 64)] do
        assert {:error, {:bad_identifier, _}} = PG.create_database(@host, bad)
        assert {:error, {:bad_identifier, _}} = PG.drop(@host, bad)
        assert {:error, {:bad_identifier, _}} = PG.columns(@host, bad)
      end

      assert steps() == []
    end
  end

  describe "unsupported_objects/2" do
    test "lists views, functions, triggers, event triggers, tables outside public and large objects" do
      use_runner(runner([{sql?("pg_event_trigger"), {:ok, ~s(["view v_users","function f"]\n)}}]))

      assert PG.unsupported_objects(@host, "live_db") == {:ok, ["view v_users", "function f"]}
      assert [{@host, %{tool: :psql, db: "live_db", sql: sql}}] = steps()

      for fragment <-
            ~w(relkind pg_proc pg_trigger pg_event_trigger pg_largeobject_metadata deptype) do
        assert sql =~ fragment
      end
    end
  end

  describe "dump/3 and load/3" do
    test "dump writes a 0600 file under the postgres home, named after the refresh" do
      use_runner(runner())
      assert :ok = PG.dump(@host, "live_db", "/tmp/opscenter_refresh_42.sql")
      assert [{@host, %{tool: :pg_dump, db: "live_db", file: file}}] = steps()
      assert file == "/var/lib/postgresql/opscenter_refresh_42.dump"
    end

    test "load restores the same file and removes it, also when the restore fails" do
      use_runner(runner([{&(&1.tool == :pg_restore), {:error, {:exit, 1, "boom"}}}]))

      assert {:error, {:load_failed, _}} =
               PG.load(@host, "t__refresh_42", "/tmp/opscenter_refresh_42.sql")

      assert [
               {@host, %{tool: :pg_restore, db: "t__refresh_42", file: f}},
               {@host, %{tool: :rm, file: f}}
             ] = steps()

      assert f == "/var/lib/postgresql/opscenter_refresh_42.dump"
    end

    test "a path not made by the refresh is refused" do
      use_runner(runner())
      assert {:error, {:bad_dump_path, _}} = PG.dump(@host, "live_db", "/tmp/../etc/passwd")
      assert steps() == []
    end
  end

  describe "create_database/2" do
    test "owned by postgres, no PUBLIC connect" do
      use_runner(runner())
      assert :ok = PG.create_database(@host, "t__refresh_1")
      assert [{@host, %{tool: :psql, db: "postgres", sql: sql}}] = steps()
      assert sql =~ ~s(CREATE DATABASE "t__refresh_1" OWNER postgres)
      assert sql =~ ~s(REVOKE CONNECT ON DATABASE "t__refresh_1" FROM PUBLIC)
    end
  end

  describe "columns/2" do
    test "reads udt names from public's base tables" do
      json =
        ~s([{"table":"users","column":"email","data_type":"varchar","nullable":false,"max_length":191},) <>
          ~s({"table":"users","column":"notes","data_type":"text","nullable":true,"max_length":null}])

      use_runner(runner([{sql?("information_schema.columns"), {:ok, json <> "\n"}}]))

      assert {:ok,
              [
                %{
                  table: "users",
                  column: "email",
                  data_type: "varchar",
                  nullable: false,
                  max_length: 191
                },
                %{
                  table: "users",
                  column: "notes",
                  data_type: "text",
                  nullable: true,
                  max_length: nil
                }
              ]} = PG.columns(@host, "t__refresh_1")

      assert [{_, %{sql: sql}}] = steps()
      assert sql =~ "udt_name"
      assert sql =~ "BASE TABLE"
    end
  end

  describe "apply/4" do
    test "one transaction: key, truncates, updates; values rendered as escaped literals" do
      use_runner(runner())

      plan = %{
        truncates: [~s(TRUNCATE TABLE "sessions")],
        updates: [{~s(UPDATE "users" SET "password" = $1, "note" = $2), ["it's", "a$1b"]}]
      }

      assert :ok = PG.apply(@host, "t__refresh_1", "abc123", plan)

      assert [{@host, %{tool: :psql, db: "t__refresh_1", single_transaction: true, sql: sql}}] =
               steps()

      assert sql =~ "SET standard_conforming_strings = on;"
      assert sql =~ "SET anon.key = 'abc123';"
      assert sql =~ ~s(TRUNCATE TABLE "sessions";)
      assert sql =~ ~s(UPDATE "users" SET "password" = 'it''s', "note" = 'a$1b';)

      # key first, then truncates, then updates
      [k, t, u] =
        Enum.map(["anon.key", "TRUNCATE", "UPDATE"], &(sql |> :binary.match(&1) |> elem(0)))

      assert k < t and t < u
    end

    test "a NUL byte in a value is refused" do
      use_runner(runner())
      plan = %{truncates: [], updates: [{~s(UPDATE "u" SET "a" = $1), ["x\0y"]}]}
      assert {:error, :nul_in_value} = PG.apply(@host, "t__refresh_1", "k", plan)
      assert steps() == []
    end
  end

  describe "counts/3" do
    test "runs every check in one query and returns them labelled" do
      use_runner(runner([{sql?("json_build_array"), {:ok, "[0, 3]\n"}}]))

      queries = [
        %{label: "a", sql: ~s|SELECT COUNT(*) AS n FROM "u" WHERE "e" LIKE '%@%'|},
        %{label: "b", sql: ~s|SELECT COUNT(*) AS n FROM "u"|}
      ]

      assert PG.counts(@host, "t__refresh_1", queries) ==
               {:ok, [%{label: "a", n: 0}, %{label: "b", n: 3}]}
    end

    test "no checks, no query" do
      use_runner(runner())
      assert PG.counts(@host, "t__refresh_1", []) == {:ok, []}
      assert steps() == []
    end
  end

  describe "swap/4" do
    test "hands scratch to test's owner, blocks and ends sessions, renames both in one transaction" do
      use_runner(runner([{sql?("pg_get_userbyid"), {:ok, ~s({"owner":"shop","default_acl":true}\n)}}]))

      assert :ok = PG.swap(@host, "shop_db", "shop_db__refresh_7", "shop_db__old_7")

      assert [
               {_, %{tool: :psql, db: "postgres", sql: owner_sql}},
               {_, %{tool: :psql, db: "shop_db__refresh_7", single_transaction: true, sql: chown}},
               {_, %{tool: :psql, db: "postgres", sql: swap}}
             ] = steps()

      assert owner_sql =~ "datname = 'shop_db'"
      assert chown =~ ~s(ALTER SCHEMA public OWNER TO "shop")
      assert chown =~ ~s(ALTER DATABASE "shop_db__refresh_7" OWNER TO "shop")

      order =
        Enum.map(
          [
            ~s(ALTER DATABASE "shop_db" ALLOW_CONNECTIONS false),
            "pg_terminate_backend",
            "BEGIN;",
            ~s(ALTER DATABASE "shop_db" RENAME TO "shop_db__old_7"),
            ~s(ALTER DATABASE "shop_db__refresh_7" RENAME TO "shop_db"),
            "COMMIT;",
            ~s(ALTER DATABASE "shop_db" ALLOW_CONNECTIONS true),
            ~s(GRANT CONNECT ON DATABASE "shop_db" TO PUBLIC)
          ],
          fn f ->
            assert {pos, _} = :binary.match(swap, f), "missing: #{f}"
            pos
          end
        )

      assert order == Enum.sort(order)
    end

    test "a database with its own ACL gets no PUBLIC connect" do
      use_runner(runner([{sql?("pg_get_userbyid"), {:ok, ~s({"owner":"shop","default_acl":false}\n)}}]))

      assert :ok = PG.swap(@host, "shop_db", "shop_db__refresh_7", "shop_db__old_7")
      [_, _, {_, %{sql: swap}}] = steps()
      refute swap =~ "TO PUBLIC"
    end

    test "a failed swap lets connections back into test" do
      use_runner(
        runner([
          {sql?("pg_get_userbyid"), {:ok, ~s({"owner":"shop","default_acl":true}\n)}},
          {sql?("RENAME TO"), {:error, {:exit, 3, "being accessed by other users"}}}
        ])
      )

      assert {:error, {:swap_failed, _}} =
               PG.swap(@host, "shop_db", "shop_db__refresh_7", "shop_db__old_7")

      [_, _, _, {_, %{tool: :psql, db: "postgres", sql: recover}}] = steps()
      assert recover =~ ~s(ALTER DATABASE "shop_db" ALLOW_CONNECTIONS true)
    end

    test "an owner name that is not a plain identifier stops the swap" do
      use_runner(
        runner([
          {sql?("pg_get_userbyid"), {:ok, ~s({"owner":"bad\\"name","default_acl":true}\n)}}
        ])
      )

      assert {:error, {:bad_identifier, _}} =
               PG.swap(@host, "shop_db", "shop_db__refresh_7", "shop_db__old_7")

      assert length(steps()) == 1
    end

    test "test's database must exist" do
      use_runner(runner([{sql?("pg_get_userbyid"), {:ok, "\n"}}]))

      assert {:error, {:no_database, "shop_db"}} =
               PG.swap(@host, "shop_db", "shop_db__refresh_7", "shop_db__old_7")
    end
  end

  describe "drop/2" do
    test "forces the drop of a database" do
      use_runner(runner())
      assert :ok = PG.drop(@host, "shop_db__old_7")
      assert [{_, %{tool: :psql, db: "postgres", sql: sql}}] = steps()
      assert sql =~ ~s|DROP DATABASE IF EXISTS "shop_db__old_7" WITH (FORCE)|
    end
  end

  describe "remote_command/1" do
    test "psql gets its SQL base64-encoded on stdin, never as shell text" do
      sql = "SELECT 'x'; -- $(rm -rf /) `id`"
      cmd = PG.remote_command(%{tool: :psql, db: "t_db", sql: sql, single_transaction: true})

      b64 = Base.encode64(sql)

      assert cmd ==
               "echo #{b64} | base64 -d | sudo -u postgres psql -X -q -A -t -v ON_ERROR_STOP=1 --single-transaction -d t_db"

      refute cmd =~ "rm -rf"
    end

    test "pg_dump, pg_restore and rm" do
      f = "/var/lib/postgresql/opscenter_refresh_1.dump"

      assert PG.remote_command(%{tool: :pg_dump, db: "l", file: f}) ==
               "sudo -u postgres sh -c 'umask 077 && pg_dump -Fc --no-owner --no-privileges -f #{f} l'"

      assert PG.remote_command(%{tool: :pg_restore, db: "s", file: f}) ==
               "sudo -u postgres pg_restore --no-owner --no-privileges --exit-on-error -d s #{f}"

      assert PG.remote_command(%{tool: :rm, file: f}) == "sudo -u postgres rm -f #{f}"
    end
  end
end

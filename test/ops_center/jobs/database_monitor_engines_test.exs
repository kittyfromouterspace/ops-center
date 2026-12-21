defmodule OpsCenter.Jobs.DatabaseMonitorEnginesTest do
  @moduledoc """
  Datastores per engine: the SQL host-service sweep (MySQL/MariaDB) and the
  Redis sweep write their own rows with their engine; the PostgreSQL catalog
  pass never touches them. Admin modules are fakes driven by app env.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Database
  alias OpsCenter.Jobs.DatabaseMonitor

  defmodule FakeSQL do
    @moduledoc false
    defp env, do: Application.fetch_env!(:ops_center, :fake_sql)
    def host_names, do: env() |> Map.keys() |> Enum.sort()

    def writable_hosts,
      do:
        (
          for_result = for({h, %{writable: true}} <- env(), do: h)
          Enum.sort(for_result)
        )

    def engine(h), do: env()[h].engine
    def list_databases(h), do: env()[h].databases
    def replication_status(h), do: env()[h].status
  end

  defmodule FakeRedis do
    @moduledoc false
    defp env, do: Application.fetch_env!(:ops_center, :fake_redis)
    def host_names, do: env() |> Map.keys() |> Enum.sort()
    def info(h, "replication"), do: {:ok, %{"role" => env()[h].role}}
    def info(_h, "memory"), do: {:ok, %{"used_memory_human" => "3.21M"}}
    def acl_users(h), do: {:ok, env()[h].users}
    def command(h, ["CLIENT", "LIST"]), do: {:ok, env()[h].clients}
  end

  setup do
    on_exit(fn ->
      Application.delete_env(:ops_center, :fake_sql)
      Application.delete_env(:ops_center, :fake_redis)
    end)
  end

  defp rows(engine) do
    Database |> Ash.read!(authorize?: false) |> Enum.filter(&(&1.engine == engine))
  end

  defp sql_fleet(primary_dbs, lag \\ 3) do
    %{
      "server1" => %{
        writable: true,
        engine: :mysql,
        databases: {:ok, primary_dbs},
        status: {:ok, nil}
      },
      "server2" => %{
        writable: false,
        engine: :mysql,
        # the replica holds the same databases, but must not be counted
        databases: {:ok, [%{"name" => "space", "size_mb" => 999, "connection_count" => 99}]},
        status: {:ok, %{io_running: "Yes", sql_running: "Yes", seconds_behind: lag}}
      }
    }
  end

  test "SQL: rows from the writable host only, tagged with the host's engine, lag from the replica" do
    Application.put_env(
      :ops_center,
      :fake_sql,
      sql_fleet([%{"name" => "space", "size_mb" => 12.4, "connection_count" => 3}])
    )

    assert :ok = DatabaseMonitor.sweep_sql(FakeSQL)

    assert [row] = rows(:mysql)
    assert row.name == "space"
    assert row.size_mb == 12
    assert row.connection_count == 3
    assert row.replication_lag_seconds == 3
    assert row.metadata["host"] == "server1"
    assert row.metadata["replication"] == "ok"
    assert rows(:mariadb) == []
  end

  test "SQL: a broken replica shows as such, with no lag" do
    fleet =
      put_in(
        sql_fleet([%{"name" => "space", "size_mb" => 1, "connection_count" => 0}])["server2"].status,
        {:ok, %{io_running: "No", sql_running: "Yes", seconds_behind: nil}}
      )

    Application.put_env(:ops_center, :fake_sql, fleet)
    assert :ok = DatabaseMonitor.sweep_sql(FakeSQL)

    assert [%{replication_lag_seconds: nil, metadata: %{"replication" => "broken"}}] =
             rows(:mysql)
  end

  test "SQL: vanished databases are pruned; nothing is pruned when no writable host answers" do
    Application.put_env(
      :ops_center,
      :fake_sql,
      sql_fleet([
        %{"name" => "space", "size_mb" => 1, "connection_count" => 0},
        %{"name" => "old", "size_mb" => 1, "connection_count" => 0}
      ])
    )

    DatabaseMonitor.sweep_sql(FakeSQL)
    assert ["old", "space"] == :mysql |> rows() |> Enum.map(& &1.name) |> Enum.sort()

    Application.put_env(
      :ops_center,
      :fake_sql,
      sql_fleet([%{"name" => "space", "size_mb" => 1, "connection_count" => 0}])
    )

    DatabaseMonitor.sweep_sql(FakeSQL)
    assert ["space"] == :mysql |> rows() |> Enum.map(& &1.name)

    down = put_in(sql_fleet([])["server1"].databases, {:error, :econnrefused})
    Application.put_env(:ops_center, :fake_sql, down)
    DatabaseMonitor.sweep_sql(FakeSQL)
    assert ["space"] == :mysql |> rows() |> Enum.map(& &1.name)
  end

  test "Redis: one row per project ACL user from the master, system users left out, connections counted" do
    clients =
      "id=1 addr=x user=space db=0\nid=2 addr=y user=space db=0\nid=3 addr=z user=opscenter-admin db=0\n"

    Application.put_env(:ops_center, :fake_redis, %{
      "server1" => %{
        role: "master",
        users: ["default", "opscenter-admin", "opscenter-repl", "space", "it"],
        clients: clients
      },
      "server2" => %{role: "slave", users: ["default", "space", "stale"], clients: ""}
    })

    assert :ok = DatabaseMonitor.sweep_redis(FakeRedis)

    by_name = :redis |> rows() |> Map.new(&{&1.name, &1})
    assert ["it", "space"] == by_name |> Map.keys() |> Enum.sort()
    assert by_name["space"].connection_count == 2
    assert by_name["it"].connection_count == 0
    assert by_name["space"].size_mb == nil
    assert by_name["space"].metadata["host"] == "server1"
    assert by_name["space"].metadata["instance_used_memory"] == "3.21M"
  end

  test "engines do not collide on a shared name, and the PostgreSQL pass leaves the others alone" do
    Application.put_env(
      :ops_center,
      :fake_sql,
      sql_fleet([%{"name" => "space", "size_mb" => 1, "connection_count" => 0}])
    )

    Application.put_env(:ops_center, :fake_redis, %{
      "server1" => %{role: "master", users: ["space"], clients: ""}
    })

    DatabaseMonitor.sweep_sql(FakeSQL)
    DatabaseMonitor.sweep_redis(FakeRedis)

    # The PG catalog scan knows nothing of these; it must not prune them.
    DatabaseMonitor.prune_vanished(MapSet.new())

    assert [_] = rows(:mysql)
    assert [_] = rows(:redis)
  end
end

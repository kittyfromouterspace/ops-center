defmodule OpsCenter.Infrastructure.DbBackupScriptTest do
  @moduledoc """
  B-45: `db-backup` also dumps the local MySQL member (on the db voter), and
  only when that member is ONLINE in its group or runs no group. The script runs
  for real here, with stand-ins for `podman`, `sudo`, `psql`, `pg_dump` and
  `curl` on PATH. The real dump against MySQL 8.4 is in
  `mysql_group_integration_test.exs`.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../infrastructure/roles/db_backup/files/db-backup", __DIR__)

  @stubs %{
    "sudo" => ~S"""
    #!/bin/bash
    # sudo -u postgres <cmd> ...
    shift 2; exec "$@"
    """,
    "psql" => ~S"""
    #!/bin/bash
    for db in ${FAKE_PG_DBS:-}; do echo "$db"; done
    """,
    "pg_dump" => ~S"""
    #!/bin/bash
    echo "-- pg dump of ${@: -1}"
    """,
    "curl" => ~S"""
    #!/bin/bash
    # Keep the reported body for the test.
    for a in "$@"; do [[ "$a" == @* ]] && cp "${a#@}" "$FAKE_OUT/reported.json"; done
    exit 0
    """,
    "podman" => ~S"""
    #!/bin/bash
    echo "$*" >> "$FAKE_OUT/podman.log"
    if [[ "$1" == container && "$2" == exists ]]; then
      [[ "${FAKE_SQL_CONTAINER:-yes}" == yes ]]; exit
    fi
    # podman exec -i <container> sh -c <helper> _ <mode> [arg]
    while [[ $# -gt 0 && "$1" != _ ]]; do shift; done
    shift; mode=$1; arg=${2:-}
    case "$mode" in
      engine) echo "${FAKE_SQL_ENGINE:-mysql}" ;;
      query)
        case "$arg" in
          *MEMBER_STATE*) echo "${FAKE_MEMBER_STATE:-ONLINE}" ;;
          *schemata*)
            [[ "${FAKE_LIST_FAIL:-}" == yes ]] && exit 1
            for db in ${FAKE_SQL_DBS:-}; do echo "$db"; done ;;
        esac ;;
      replica)
        [[ "${FAKE_REPLICA_FAIL:-}" == yes ]] && exit 1
        printf '%b' "${FAKE_REPLICA_STATUS:-}" ;;
      dump)
        [[ " ${FAKE_DUMP_FAIL:-} " == *" $arg "* ]] && exit 1
        echo "-- mysql dump of $arg" ;;
    esac
    """
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "db-backup-test-#{System.unique_integer([:positive])}")
    bin = Path.join(dir, "bin")
    out = Path.join(dir, "out")
    backups = Path.join(dir, "backups")
    Enum.each([bin, out, backups], &File.mkdir_p!/1)

    for {name, body} <- @stubs do
      path = Path.join(bin, name)
      File.write!(path, body)
      File.chmod!(path, 0o755)
    end

    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, bin: bin, out: out, backups: backups}
  end

  defp run(ctx, env_lines, fake_env) do
    env_file = Path.join(ctx.dir, "db-backup.env")

    File.write!(
      env_file,
      Enum.join(
        [
          "BACKUP_DIR=#{ctx.backups}",
          "LOG_DIR=#{Path.join(ctx.dir, "log")}",
          "TARSNAP_ENABLED=false",
          "OPS_CENTER_URL=https://ops.example.test",
          "INTERNAL_API_TOKEN=test-token"
          | env_lines
        ],
        "\n"
      )
    )

    env =
      [
        {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
        {"DB_BACKUP_ENV_FILE", env_file},
        {"FAKE_OUT", ctx.out}
      ] ++ fake_env

    {output, code} = System.cmd("bash", [@script], env: env, stderr_to_stdout: true)
    status = ctx.backups |> Path.join("last-backup.json") |> File.read!() |> Jason.decode!()
    {code, output, status}
  end

  defp files(ctx), do: ctx.backups |> File.ls!() |> Enum.reject(&(&1 == "last-backup.json")) |> Enum.sort()

  test "the script is valid bash" do
    assert {_, 0} = System.cmd("bash", ["-n", @script], stderr_to_stdout: true)
  end

  test "without the MySQL pass nothing changes for PostgreSQL", ctx do
    {code, _out, status} = run(ctx, [], [{"FAKE_PG_DBS", "app ops_center"}])

    assert code == 0
    assert status["databases"] == ["app", "ops_center"]
    assert status["sql_databases"] == []
    assert Enum.all?(files(ctx), &String.ends_with?(&1, ".sql.gz"))
    refute File.exists?(Path.join(ctx.out, "podman.log"))
  end

  test "an ONLINE member: every MySQL database dumped and reported with its engine", ctx do
    {code, _out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true", "MYSQL_CONTAINER=mariadb"], [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_DBS", "shop blog"}
      ])

    assert code == 0
    assert status["status"] == "completed"
    assert status["databases"] == ["app"]
    assert status["sql_engine"] == "mysql"
    assert status["sql_databases"] == ["shop", "blog"]

    names = files(ctx)
    assert Enum.any?(names, &String.starts_with?(&1, "mysql-shop_"))
    assert Enum.any?(names, &String.starts_with?(&1, "mysql-blog_"))

    [shop] = Enum.filter(names, &String.starts_with?(&1, "mysql-shop_"))
    {dump, 0} = System.cmd("gzip", ["-dc", Path.join(ctx.backups, shop)])
    assert dump =~ "mysql dump of shop"

    reported = ctx.out |> Path.join("reported.json") |> File.read!() |> Jason.decode!()
    assert reported["sql_databases"] == ["shop", "blog"]
    assert reported["sql_engine"] == "mysql"
  end

  test "a member that is not ONLINE is not dumped: the run is partial and says why", ctx do
    {code, out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_DBS", "shop"},
        {"FAKE_MEMBER_STATE", "RECOVERING"}
      ])

    assert code == 1
    assert status["status"] == "partial"
    assert status["sql_databases"] == []
    assert "mysql:*" in status["failed"]
    assert out =~ "RECOVERING"
    refute Enum.any?(files(ctx), &String.starts_with?(&1, "mysql-"))
  end

  test "a server in no group (NONE) is dumped", ctx do
    {code, _out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_DBS", "shop"},
        {"FAKE_MEMBER_STATE", "NONE"}
      ])

    assert code == 0
    assert status["sql_databases"] == ["shop"]
  end

  test "one failed dump fails only that database", ctx do
    {code, _out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_DBS", "shop blog"},
        {"FAKE_DUMP_FAIL", "blog"}
      ])

    assert code == 1
    assert status["sql_databases"] == ["shop"]
    assert "mysql:blog" in status["failed"]
    refute Enum.any?(files(ctx), &String.starts_with?(&1, "mysql-blog_"))
  end

  test "no MySQL container: the run is partial, PostgreSQL still dumped", ctx do
    {code, _out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_CONTAINER", "no"}
      ])

    assert code == 1
    assert status["databases"] == ["app"]
    assert "mysql:*" in status["failed"]
  end

  test "a MySQL-only host (PostgreSQL pass off) works and reports", ctx do
    {code, _out, status} =
      run(ctx, ["PG_BACKUP_ENABLED=false", "MYSQL_BACKUP_ENABLED=true"], [
        {"FAKE_SQL_DBS", "shop"}
      ])

    assert code == 0
    assert status["databases"] == []
    assert status["sql_databases"] == ["shop"]
    assert File.exists?(Path.join(ctx.out, "reported.json"))
  end

  # B-85: outside a group the pass may run on an async replica. It must be a
  # healthy one: a replica that stopped or lags gives an old dump that looks
  # fresh.
  @replica_ok "*************************** 1. row ***************************\\n" <>
                "             Replica_IO_State: Waiting for source to send event\\n" <>
                "           Replica_IO_Running: Yes\\n" <>
                "          Replica_SQL_Running: Yes\\n" <>
                "        Seconds_Behind_Source: 0\\n" <>
                "    Replica_SQL_Running_State: Replica has read all relay log\\n"

  defp replica_run(ctx, status, extra \\ []) do
    run(
      ctx,
      ["MYSQL_BACKUP_ENABLED=true"] ++ extra,
      [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_DBS", "shop"},
        {"FAKE_MEMBER_STATE", "NONE"},
        {"FAKE_REPLICA_STATUS", status}
      ]
    )
  end

  test "a healthy async replica is dumped", ctx do
    {code, out, status} = replica_run(ctx, @replica_ok)

    assert code == 0
    assert status["sql_databases"] == ["shop"]
    assert out =~ "replica"
  end

  test "a replica whose replication stopped is not dumped", ctx do
    stopped = String.replace(@replica_ok, "Replica_SQL_Running: Yes", "Replica_SQL_Running: No")
    {code, out, status} = replica_run(ctx, stopped)

    assert code == 1
    assert status["status"] == "partial"
    assert status["sql_databases"] == []
    assert "mysql:*" in status["failed"]
    assert out =~ "Replica_SQL_Running"
    refute Enum.any?(files(ctx), &String.starts_with?(&1, "mysql-"))
  end

  test "a replica that is still connecting is not dumped", ctx do
    connecting =
      String.replace(@replica_ok, "Replica_IO_Running: Yes", "Replica_IO_Running: Connecting")

    {code, _out, status} = replica_run(ctx, connecting)

    assert code == 1
    assert "mysql:*" in status["failed"]
  end

  test "a replica behind the limit is not dumped, and the limit is configurable", ctx do
    lagging =
      String.replace(@replica_ok, "Seconds_Behind_Source: 0", "Seconds_Behind_Source: 900")

    {code, out, status} = replica_run(ctx, lagging)
    assert code == 1
    assert "mysql:*" in status["failed"]
    assert out =~ "900"
    assert out =~ "300"

    {code, _out, status} = replica_run(ctx, lagging, ["MYSQL_MAX_REPLICA_LAG_SECONDS=3600"])
    assert code == 0
    assert status["sql_databases"] == ["shop"]
  end

  test "a replica with unknown lag (NULL) is not dumped", ctx do
    unknown =
      String.replace(@replica_ok, "Seconds_Behind_Source: 0", "Seconds_Behind_Source: NULL")

    {code, out, status} = replica_run(ctx, unknown)

    assert code == 1
    assert "mysql:*" in status["failed"]
    assert out =~ "unknown"
  end

  test "MariaDB's field names are understood", ctx do
    mariadb_stopped =
      "*************************** 1. row ***************************\\n" <>
        "             Slave_IO_Running: No\\n" <>
        "            Slave_SQL_Running: Yes\\n" <>
        "        Seconds_Behind_Master: NULL\\n"

    {code, out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_DBS", "shop"},
        {"FAKE_SQL_ENGINE", "mariadb"},
        {"FAKE_REPLICA_STATUS", mariadb_stopped}
      ])

    assert code == 1
    assert "mysql:*" in status["failed"]
    assert out =~ "Slave_IO_Running"

    mariadb_ok =
      mariadb_stopped
      |> String.replace("Slave_IO_Running: No", "Slave_IO_Running: Yes")
      |> String.replace("Seconds_Behind_Master: NULL", "Seconds_Behind_Master: 2")

    {code, _out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_DBS", "shop"},
        {"FAKE_SQL_ENGINE", "mariadb"},
        {"FAKE_REPLICA_STATUS", mariadb_ok}
      ])

    assert code == 0
    assert status["sql_engine"] == "mariadb"
    assert status["sql_databases"] == ["shop"]
  end

  test "a replication state that cannot be read fails the pass", ctx do
    {code, _out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_DBS", "shop"},
        {"FAKE_MEMBER_STATE", "NONE"},
        {"FAKE_REPLICA_FAIL", "yes"}
      ])

    assert code == 1
    assert "mysql:*" in status["failed"]
    assert status["sql_databases"] == []
  end

  test "a group member is judged by its group state, not by replica channels", ctx do
    # A group member also lists its group channels in SHOW REPLICA STATUS
    # (no IO thread there). ONLINE is the whole answer for it.
    group_channel =
      String.replace(@replica_ok, "Replica_IO_Running: Yes", "Replica_IO_Running: No")

    {code, _out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_DBS", "shop"},
        {"FAKE_MEMBER_STATE", "ONLINE"},
        {"FAKE_REPLICA_STATUS", group_channel}
      ])

    assert code == 0
    assert status["sql_databases"] == ["shop"]
  end

  # B-85: a failed listing used to look like a server without databases.
  test "a failed database listing fails the pass instead of dumping nothing", ctx do
    {code, out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [
        {"FAKE_PG_DBS", "app"},
        {"FAKE_SQL_DBS", "shop"},
        {"FAKE_LIST_FAIL", "yes"}
      ])

    assert code == 1
    assert status["status"] == "partial"
    assert "mysql:*" in status["failed"]
    assert status["databases"] == ["app"]
    assert out =~ "could not list"
  end

  test "a server without databases is still a clean run", ctx do
    {code, _out, status} =
      run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [{"FAKE_PG_DBS", "app"}])

    assert code == 0
    assert status["sql_databases"] == []
    assert status["failed"] == []
  end

  test "the role hands the lag limit to the script" do
    role = Path.expand("../../infrastructure/roles/db_backup", __DIR__)

    assert File.read!(Path.join(role, "defaults/main.yml")) =~
             ~r/^db_backup_mysql_max_replica_lag: 300$/m

    assert File.read!(Path.join(role, "templates/db-backup.env.j2")) =~
             "MYSQL_MAX_REPLICA_LAG_SECONDS={{ db_backup_mysql_max_replica_lag }}"
  end

  # The env file holds the internal API token: `--check --diff` must not print it.
  test "the env file task never shows a diff" do
    tasks =
      File.read!(Path.expand("../../infrastructure/roles/db_backup/tasks/main.yml", __DIR__))

    [_, task] = Regex.run(~r/- name: Write db-backup env file\n(.*?)\n\n/s, tasks)
    assert task =~ ~r/^  diff: false$/m
  end

  test "the root password never appears on a command line", ctx do
    run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [{"FAKE_PG_DBS", "app"}, {"FAKE_SQL_DBS", "shop"}])
    log = File.read!(Path.join(ctx.out, "podman.log"))
    refute log =~ ~r/\s-p\S|--password/
    assert log =~ "MYSQL_ROOT_PASSWORD"
  end
end

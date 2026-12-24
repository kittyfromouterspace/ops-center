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
          *schemata*) for db in ${FAKE_SQL_DBS:-}; do echo "$db"; done ;;
        esac ;;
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

  test "the root password never appears on a command line", ctx do
    run(ctx, ["MYSQL_BACKUP_ENABLED=true"], [{"FAKE_PG_DBS", "app"}, {"FAKE_SQL_DBS", "shop"}])
    log = File.read!(Path.join(ctx.out, "podman.log"))
    refute log =~ ~r/\s-p\S|--password/
    assert log =~ "MYSQL_ROOT_PASSWORD"
  end
end

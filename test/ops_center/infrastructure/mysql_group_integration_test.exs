defmodule OpsCenter.Infrastructure.MySQLGroupIntegrationTest do
  @moduledoc """
  B-45: B-31's Group Replication on real MySQL 8.4, end to end. It runs three
  podman containers with the role's group flags, and uses the role's own
  `opscenter-mysql-group` tool and `db-backup` script. It covers:

    * the tool refuses to form a group over a table without a primary key, and
      `MariaDBAdmin.unfit_tables/1` names it;
    * bootstrap on the member with the data; two empty members join;
    * `group_members/1`, `writable_hosts/0` and `replication_status/1` against
      a real group;
    * the async tools refuse group members;
    * `db-backup` dumps a secondary, and the dump restores into the group;
    * the primary stops: the other weighted member takes over, the voter
      (weight 0) never does, and the old primary rejoins by itself;
    * `MysqlTablesNotGroupReady` sees a table a later migration adds.

  Excluded by default; run with

      mix test --include external_containers test/ops_center/infrastructure/mysql_group_integration_test.exs
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Infrastructure.MariaDBAdmin
  alias OpsCenter.Monitoring.Rules.MysqlTablesNotGroupReady

  @moduletag :external_containers
  @moduletag timeout: 900_000

  if !System.find_executable("podman") do
    @moduletag skip: "podman not available"
  end

  @image "docker.io/library/mysql:8.4"
  @root_pw "TestRootPw123"
  @gr_pw "TestGrPw123456"
  @group_name "6f1b0c9e-3a52-5d7e-9a54-2b8c1d0e7f31"
  @tool Path.expand("../../../infrastructure/roles/mariadb/files/opscenter-mysql-group", __DIR__)
  @backup Path.expand("../../../infrastructure/roles/db_backup/files/db-backup", __DIR__)

  defp free_port do
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    port
  end

  defp wait_until(fun, attempts \\ 120) do
    case fun.() do
      :ok ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(1_000)
        wait_until(fun, attempts - 1)

      other ->
        {:error, other}
    end
  end

  # The role's MySQL group flags (roles/mariadb, mariadb_group_replication).
  defp start_member(m, ips) do
    seeds = Enum.map_join(ips, ",", &"#{&1}:33061")

    {_, 0} =
      System.cmd(
        "podman",
        [
          "run",
          "-d",
          "--name",
          m.name,
          "--network",
          m.net,
          "--ip",
          m.ip,
          "-p",
          "127.0.0.1:#{m.port}:3307",
          "-e",
          "MYSQL_ROOT_PASSWORD=#{@root_pw}",
          "-e",
          "MYSQL_ROOT_HOST=%",
          @image,
          "--port=3307",
          "--mysqlx=OFF",
          "--server-id=#{m.id}",
          "--gtid-mode=ON",
          "--enforce-gtid-consistency=ON",
          "--log-bin=mysql-bin",
          "--host-cache-size=0",
          "--skip-name-resolve",
          "--report-host=#{m.ip}",
          "--report-port=3307",
          "--disabled-storage-engines=MyISAM,BLACKHOLE,FEDERATED,ARCHIVE,MEMORY",
          "--plugin-load-add=group_replication.so",
          "--plugin-load-add=mysql_clone.so",
          "--loose-group-replication-group-name=#{@group_name}",
          "--loose-group-replication-local-address=#{m.ip}:33061",
          "--loose-group-replication-group-seeds=#{seeds}",
          "--loose-group-replication-ip-allowlist=#{m.subnet}",
          "--loose-group-replication-start-on-boot=OFF",
          "--loose-group-replication-bootstrap-group=OFF",
          "--loose-group-replication-single-primary-mode=ON",
          "--loose-group-replication-member-weight=#{m.weight}",
          "--loose-group-replication-exit-state-action=OFFLINE_MODE",
          "--loose-group-replication-unreachable-majority-timeout=30",
          "--loose-group-replication-autorejoin-tries=2016",
          "--loose-group-replication-recovery-get-public-key=ON"
        ],
        stderr_to_stdout: true
      )
  end

  defp host(m),
    do: %{"host" => "127.0.0.1", "port" => m.port, "user" => "root", "password" => @root_pw, "engine" => "mysql"}

  defp sql(m, statement) do
    {:ok, conn} =
      MyXQL.start_link(hostname: "127.0.0.1", port: m.port, username: "root", password: @root_pw)

    try do
      %{rows: rows} = MyXQL.query!(conn, statement, [], query_type: :text)
      rows
    after
      GenServer.stop(conn)
    end
  end

  defp try_sql(m, statement) do
    sql(m, statement)
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  # The role's tool, as roles/mariadb calls it. The password goes on stdin.
  defp tool(m, command, extra_env \\ []) do
    System.cmd("sh", ["-c", ~s(printf '%s\\n' "$GRPW" | bash "$TOOL" "$CMD")],
      env:
        [
          {"GRPW", @gr_pw},
          {"TOOL", @tool},
          {"CMD", command},
          {"MYSQL_CONTAINER", m.name},
          {"MYSQL_HOST", m.ip},
          {"MYSQL_PORT", "3307"}
        ] ++ extra_env,
      stderr_to_stdout: true
    )
  end

  defp group_view(name) do
    case MariaDBAdmin.group_members(name) do
      {:ok, members} -> Map.new(members, &{&1.host, {&1.state, &1.role}})
      _ -> %{}
    end
  end

  setup do
    suffix = System.unique_integer([:positive])
    octet = 100 + rem(suffix, 150)
    subnet = "10.98.#{octet}.0/24"
    net = "opscenter-gr-test-#{suffix}"

    {_, 0} =
      System.cmd("podman", ["network", "create", "--subnet", subnet, net], stderr_to_stdout: true)

    members =
      for {id, weight} <- [{1, 50}, {2, 50}, {3, 0}] do
        %{
          key: "m#{id}",
          id: id,
          name: "opscenter-gr-test-#{suffix}-m#{id}",
          ip: "10.98.#{octet}.#{10 + id}",
          port: free_port(),
          weight: weight,
          net: net,
          subnet: subnet
        }
      end

    ips = Enum.map(members, & &1.ip)
    Enum.each(members, &start_member(&1, ips))

    Application.put_env(:ops_center, :mariadb_hosts, Map.new(members, &{&1.key, host(&1)}))

    on_exit(fn ->
      Application.delete_env(:ops_center, :mariadb_hosts)
      for m <- members, do: System.cmd("podman", ["rm", "-f", m.name], stderr_to_stdout: true)
      System.cmd("podman", ["network", "rm", "-f", net], stderr_to_stdout: true)
    end)

    for m <- members, do: assert(:ok == wait_until(fn -> MariaDBAdmin.ping(m.key) end, 180))

    [m1, m2, m3] = members
    %{m1: m1, m2: m2, m3: m3}
  end

  @tag :tmp_dir
  test "a MySQL 8.4 group: guards, backups, failover, rejoin", %{
    m1: m1,
    m2: m2,
    m3: m3,
    tmp_dir: tmp
  } do
    peers = fn m -> [m1, m2, m3] |> Kernel.--([m]) |> Enum.map_join(" ", &"#{&1.ip}:3307") end

    # --- data, including one table the group could not replicate ----------
    _ = sql(m1, "CREATE DATABASE app")
    _ = sql(m1, "CREATE TABLE app.items (id INT PRIMARY KEY, name VARCHAR(20))")
    _ = sql(m1, "INSERT INTO app.items VALUES (1, 'before')")
    # GR accepts a unique key over NOT NULL columns (Prisma's implicit m2m).
    _ = sql(m1, "CREATE TABLE app._AToB (A INT NOT NULL, B INT NOT NULL, UNIQUE KEY ab (A, B))")
    _ = sql(m1, "CREATE TABLE app.loose (a INT, b INT)")

    assert {:ok, ["app.loose:no_primary_key"]} = MariaDBAdmin.unfit_tables("m1")

    {out, code} = tool(m1, "bootstrap", [{"GR_PEERS", peers.(m1)}])
    assert code == 3
    assert out =~ "error=tables_not_group_ready app.loose:no_primary_key"

    _ = sql(m1, "ALTER TABLE app.loose ADD COLUMN id INT AUTO_INCREMENT PRIMARY KEY FIRST")
    assert {:ok, []} = MariaDBAdmin.unfit_tables("m1")

    # --- form the group: bootstrap where the data is, the others join -----
    {out, 0} = tool(m1, "bootstrap", [{"GR_PEERS", peers.(m1)}])
    assert out =~ "result=bootstrapped"

    for m <- [m2, m3] do
      {out, 0} = tool(m, "join")
      assert out =~ "result=joined", out
    end

    assert %{} = view = group_view("m1")
    assert view[m1.ip] == {"ONLINE", "PRIMARY"}
    assert view[m2.ip] == {"ONLINE", "SECONDARY"}
    assert view[m3.ip] == {"ONLINE", "SECONDARY"}

    assert MariaDBAdmin.writable_hosts() == ["m1"]
    assert {:ok, nil} = MariaDBAdmin.replication_status("m1")
    assert {:ok, %{group: true, io_running: "Yes"}} = MariaDBAdmin.replication_status("m3")
    assert sql(m3, "SELECT name FROM app.items") == [["before"]]

    # --- the async tools refuse group members ------------------------------
    assert {:error, {:group_replication_member, "ONLINE"}} = MariaDBAdmin.promote_replica("m2")

    assert {:error, {:group_replication_member, "ONLINE"}} =
             MariaDBAdmin.configure_replica("m3", "m1", "repl", "ReplPw123456", "")

    assert {:error, {:group_replication_member, "ONLINE"}} = MariaDBAdmin.seed_replica("m2", "m1")
    assert sql(m2, "SELECT @@super_read_only") == [[1]]

    # --- db-backup on a secondary, restored into the group -----------------
    env_file = Path.join(tmp, "db-backup.env")

    File.write!(env_file, """
    BACKUP_DIR=#{Path.join(tmp, "backups")}
    LOG_DIR=#{Path.join(tmp, "log")}
    PG_BACKUP_ENABLED=false
    MYSQL_BACKUP_ENABLED=true
    MYSQL_CONTAINER=#{m3.name}
    TARSNAP_ENABLED=false
    OPS_CENTER_URL=
    """)

    {out, 0} =
      System.cmd("bash", [@backup],
        env: [{"DB_BACKUP_ENV_FILE", env_file}],
        stderr_to_stdout: true
      )

    assert out =~ "member ONLINE"

    status = tmp |> Path.join("backups/last-backup.json") |> File.read!() |> Jason.decode!()
    assert status["sql_engine"] == "mysql"
    assert status["sql_databases"] == ["app"]

    [dump_file] =
      tmp |> Path.join("backups") |> Path.join("mysql-app_*.sql.gz") |> Path.wildcard()

    {dump, 0} = System.cmd("gzip", ["-dc", dump_file])
    assert dump =~ "INSERT INTO `items` VALUES (1,'before')"
    refute dump =~ "GTID_PURGED"

    _ = sql(m1, "INSERT INTO app.items VALUES (2, 'after-dump')")

    {_, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          ~s(gzip -dc "$DUMP" | podman exec -i "$C" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot')
        ],
        env: [{"DUMP", dump_file}, {"C", m1.name}],
        stderr_to_stdout: true
      )

    assert :ok ==
             wait_until(fn ->
               if try_sql(m3, "SELECT id FROM app.items ORDER BY id") == [[1]], do: :ok
             end)

    # --- failover: the primary stops ---------------------------------------
    _ = sql(m1, "INSERT INTO app.items VALUES (3, 'before-failover')")
    {_, 0} = System.cmd("podman", ["stop", "-t", "5", m1.name], stderr_to_stdout: true)

    assert :ok ==
             wait_until(fn ->
               if group_view("m2")[m2.ip] == {"ONLINE", "PRIMARY"}, do: :ok
             end)

    # The voter (weight 0) stays a secondary.
    assert group_view("m2")[m3.ip] == {"ONLINE", "SECONDARY"}
    assert :ok == wait_until(fn -> if MariaDBAdmin.writable_hosts() == ["m2"], do: :ok end)
    _ = sql(m2, "INSERT INTO app.items VALUES (4, 'on-new-primary')")

    # --- the old primary rejoins by itself (start_on_boot persisted) -------
    {_, 0} = System.cmd("podman", ["start", m1.name], stderr_to_stdout: true)

    assert :ok ==
             wait_until(
               fn -> if group_view("m2")[m1.ip] == {"ONLINE", "SECONDARY"}, do: :ok end,
               300
             )

    assert :ok ==
             wait_until(fn ->
               if try_sql(m1, "SELECT id FROM app.items ORDER BY id") == [[1], [3], [4]], do: :ok
             end)

    assert sql(m1, "SELECT @@super_read_only") == [[1]]

    # --- a later migration adds a table the group refuses writes to -------
    assert MysqlTablesNotGroupReady.evaluate() == []
    _ = sql(m2, "CREATE TABLE app.audit (msg TEXT)")

    assert [
             %{
               scope_key: "mysql-unfit-tables",
               metadata: %{"tables" => ["app.audit:no_primary_key"]}
             }
           ] =
             MysqlTablesNotGroupReady.evaluate()

    assert_raise MyXQL.Error, fn -> sql(m2, "INSERT INTO app.audit VALUES ('x')") end
  end
end

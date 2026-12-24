defmodule OpsCenter.Infrastructure.MariaDBRoleTest do
  @moduledoc """
  B-5086: roles/mariadb renders correctly for both engines (mariadb, mysql)
  and derives primary/replica and server ids from the compute group. The
  cases live in infrastructure/tests/mariadb_engine.yml (local, no host
  contacted). Skipped where ansible-playbook is not installed.
  """
  use ExUnit.Case, async: true

  @infra Path.expand("../../infrastructure", __DIR__)

  @tag :tmp_dir
  test "both engines render as expected", %{tmp_dir: dir} do
    # infrastructure/ansible.cfg names a vault password file; the cases
    # need no secret, so hand it a dummy (as external_access_role_test does).
    vault = Path.join(dir, "no-vault.sh")
    File.write!(vault, "#!/bin/sh\necho unused\n")
    File.chmod!(vault, 0o700)

    if System.find_executable("ansible-playbook") == nil do
      IO.puts("ansible-playbook not installed: mariadb role test skipped")
    else
      {out, code} =
        System.cmd("ansible-playbook", ["-i", "localhost,", "tests/mariadb_engine.yml"],
          cd: @infra,
          stderr_to_stdout: true,
          env: [{"ANSIBLE_NOCOLOR", "1"}, {"ANSIBLE_VAULT_PASSWORD_FILE", vault}]
        )

      assert code == 0,
             "mariadb role cases failed:\n" <>
               (out |> String.split("\n") |> Enum.take(-40) |> Enum.join("\n"))

      assert out =~ "mariadb engine cases behaved as expected"
    end
  end

  @tag :tmp_dir
  test "three MySQL members render a Group Replication group (B-31)", %{tmp_dir: dir} do
    vault = Path.join(dir, "no-vault.sh")
    File.write!(vault, "#!/bin/sh\necho unused\n")
    File.chmod!(vault, 0o700)

    if System.find_executable("ansible-playbook") == nil do
      IO.puts("ansible-playbook not installed: mariadb group test skipped")
    else
      {out, code} =
        System.cmd("ansible-playbook", ["-i", "localhost,", "tests/mariadb_group.yml"],
          cd: @infra,
          stderr_to_stdout: true,
          env: [{"ANSIBLE_NOCOLOR", "1"}, {"ANSIBLE_VAULT_PASSWORD_FILE", vault}]
        )

      assert code == 0,
             "mariadb group cases failed:\n" <>
               (out |> String.split("\n") |> Enum.take(-40) |> Enum.join("\n"))

      assert out =~ "mariadb group cases behaved as expected"
    end
  end

  @tasks Path.expand("../../infrastructure/roles/mariadb/tasks/main.yml", __DIR__)

  # Both images (mysql:8.4, mariadb:11) run the server as uid/gid 999 and
  # chown the data directory only at container start. A role run that resets
  # it to root 0755 leaves the server unable to delete its own files: binlog
  # purge and RESET BINARY LOGS AND GTIDS fail (seen on the first fleet run,
  # "Failed to delete file './mysql-bin.000001'").
  test "the data directory belongs to the container's mysql user" do
    task =
      @tasks
      |> YamlElixir.read_from_file!()
      |> Enum.find(&(&1["name"] == "Create mariadb data directory"))

    file = task["ansible.builtin.file"]
    assert to_string(file["owner"]) == "999"
    assert to_string(file["group"]) == "999"
    assert file["mode"] == "0750"
  end

  # MySQL replicas are read-only for every client (direct writes become
  # errant GTIDs). Not a server flag: the image's first-boot init runs the
  # server with the same flags and super_read_only breaks it. The role sets
  # it persistently once the real server answers over TCP (the entrypoint's
  # temporary init server listens on the socket only).
  test "MySQL replicas are made read-only after start, over TCP, replicas only" do
    tasks = YamlElixir.read_from_file!(@tasks)
    names = Enum.map(tasks, & &1["name"])

    task = Enum.find(tasks, &(&1["name"] == "Keep MySQL replicas read-only"))
    assert task, "task missing"
    cmd = task["ansible.builtin.command"]
    assert cmd =~ "SET PERSIST super_read_only = ON"
    assert cmd =~ "--protocol=TCP"
    assert task["when"] |> List.wrap() |> Enum.join(" ") =~ "mariadb_role == 'replica'"
    assert task["when"] |> List.wrap() |> Enum.join(" ") =~ "mariadb_engine == 'mysql'"

    flush = Enum.find_index(names, &(&1 == "Apply a pending mariadb restart first"))
    assert flush && flush < Enum.find_index(names, &(&1 == "Keep MySQL replicas read-only"))

    refute File.read!(
             Path.expand(
               "../../infrastructure/roles/mariadb/templates/mariadb.container.j2",
               __DIR__
             )
           ) =~ "read-only"
  end
end

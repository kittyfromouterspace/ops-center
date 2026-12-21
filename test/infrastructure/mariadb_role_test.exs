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
end

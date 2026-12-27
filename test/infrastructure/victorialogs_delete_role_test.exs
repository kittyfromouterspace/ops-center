defmodule OpsCenter.Infrastructure.VictoriaLogsDeleteRoleTest do
  @moduledoc """
  B-5166 follow-up: roles/victorialogs tasks_from delete deletes leaked log
  entries through VictoriaLogs' delete API. The cases live in
  infrastructure/tests/victorialogs_delete.yml (local, a stub of the
  select/delete API that behaves like VictoriaLogs v1.55.0, no host
  contacted). Skipped where ansible-playbook is not installed.
  """
  use ExUnit.Case, async: true

  # B-5410: ansible-playbook starts slowly on a loaded machine; the default
  # 60 s made the gate fail on unrelated changes.
  @moduletag timeout: 180_000

  @infra Path.expand("../../infrastructure", __DIR__)

  @tag :tmp_dir
  test "dry run counts, guards refuse, a confirmed run deletes only the matches",
       %{tmp_dir: dir} do
    vault = Path.join(dir, "no-vault.sh")
    File.write!(vault, "#!/bin/sh\necho unused\n")
    File.chmod!(vault, 0o700)

    if System.find_executable("ansible-playbook") == nil do
      IO.puts("ansible-playbook not installed: victorialogs delete test skipped")
    else
      {out, code} =
        System.cmd(
          "ansible-playbook",
          [
            "-i",
            "localhost,",
            "-c",
            "local",
            "tests/victorialogs_delete.yml",
            "-e",
            "vl_tmp=#{dir}"
          ],
          cd: @infra,
          stderr_to_stdout: true,
          env: [{"ANSIBLE_NOCOLOR", "1"}, {"ANSIBLE_VAULT_PASSWORD_FILE", vault}]
        )

      assert code == 0,
             "victorialogs delete cases failed:\n" <>
               (out |> String.split("\n") |> Enum.take(-60) |> Enum.join("\n"))

      assert out =~ "victorialogs delete cases behaved as expected"
      assert out =~ "2 log entries match"

      # Counts only: no log content and no credential in the run's output.
      refute out =~ "CANARY-5166"
      refute out =~ "k3y-5166"
      refute out =~ "pw-5166"
    end
  end

  test "delete is enabled on the store only, never on the insert frontend" do
    store = File.read!(Path.join(@infra, "roles/victorialogs/templates/victorialogs.service.j2"))

    insert =
      File.read!(Path.join(@infra, "roles/victorialogs/templates/victorialogs-insert.service.j2"))

    assert store =~ "-delete.enable"
    assert store =~ "-deleteAuthKey=file://"
    refute insert =~ "delete"

    defaults = File.read!(Path.join(@infra, "roles/victorialogs/defaults/main.yml"))
    assert defaults =~ ~r/^victorialogs_delete_enable: false$/m
  end
end

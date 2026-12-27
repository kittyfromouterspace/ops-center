defmodule OpsCenter.Infrastructure.ExternalAccessRoleTest do
  @moduledoc """
  B-4963: the external_access Ansible role validates the onboarding policy and
  refuses to lock the operator out. Its cases live in
  infrastructure/tests/external_access.yml (run locally, no host contacted).
  Skipped where ansible-playbook is not installed.
  """
  use ExUnit.Case, async: true

  # B-5410: ansible-playbook starts slowly on a loaded machine; the default
  # 60 s made the gate fail on unrelated changes.
  @moduletag timeout: 180_000

  @infra Path.expand("../../infrastructure", __DIR__)

  @tag :tmp_dir
  test "every external_access case passes or is refused as expected", %{tmp_dir: dir} do
    if System.find_executable("ansible-playbook") == nil do
      IO.puts("ansible-playbook not installed: external_access role test skipped")
    else
      vault = Path.join(dir, "no-vault.sh")
      File.write!(vault, "#!/bin/sh\necho unused\n")
      File.chmod!(vault, 0o700)

      {out, code} =
        System.cmd("ansible-playbook", ["-i", "localhost,", "tests/external_access.yml"],
          cd: @infra,
          stderr_to_stdout: true,
          env: [
            {"ANSIBLE_VAULT_PASSWORD_FILE", vault},
            {"ANSIBLE_ROLES_PATH", Path.join(@infra, "roles")},
            {"ANSIBLE_NOCOLOR", "1"}
          ]
        )

      assert code == 0, "external_access role cases failed:\n" <> tail(out)
      assert out =~ ~r/all \d+ external_access cases behaved as expected/
    end
  end

  defp tail(out), do: out |> String.split("\n") |> Enum.take(-40) |> Enum.join("\n")
end

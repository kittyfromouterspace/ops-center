defmodule OpsCenter.Infrastructure.ReleaseRefRoleTest do
  @moduledoc """
  roles/release_ref: Ansible takes the platform release from the installation
  (GET /api/v1/release) and refuses a pin older than that. The decision table
  lives in infrastructure/tests/release_ref.yml (local, a tiny HTTP stub, no
  host contacted). Skipped where ansible-playbook is not installed.
  """
  use ExUnit.Case, async: true

  # B-5410: ansible-playbook starts slowly on a loaded machine; the default
  # 60 s made the gate fail on unrelated changes.
  @moduletag timeout: 180_000

  @infra Path.expand("../../infrastructure", __DIR__)

  @tag :tmp_dir
  test "the decision table holds, including the downgrade refusal", %{tmp_dir: dir} do
    vault = Path.join(dir, "no-vault.sh")
    File.write!(vault, "#!/bin/sh\necho unused\n")
    File.chmod!(vault, 0o700)

    if System.find_executable("ansible-playbook") == nil do
      IO.puts("ansible-playbook not installed: release_ref role test skipped")
    else
      {out, code} =
        System.cmd(
          "ansible-playbook",
          ["-i", "localhost,", "-c", "local", "tests/release_ref.yml"],
          cd: @infra,
          stderr_to_stdout: true,
          env: [{"ANSIBLE_NOCOLOR", "1"}, {"ANSIBLE_VAULT_PASSWORD_FILE", vault}]
        )

      assert code == 0,
             "release_ref cases failed:\n" <>
               (out |> String.split("\n") |> Enum.take(-40) |> Enum.join("\n"))

      assert out =~ "release_ref cases behaved as expected"
      # The operator sees which release a run uses, and where it came from.
      assert out =~ "Platform release for this run: v1.4.2 (from the installation"
      assert out =~ "Platform release for this run: v1.10.0 (from the pin"
    end
  end

  # A consumer that skipped the role would read the inventory's pin unchecked,
  # which is the stale-pin downgrade this role exists to stop.
  test "every role and play that reads ops_center_release_ref resolves it first" do
    roles =
      for dir <- Path.wildcard(Path.join(@infra, "roles/*")),
          Path.basename(dir) != "release_ref",
          dir |> Path.join("**/*") |> Path.wildcard() |> Enum.any?(&reads_ref?/1) do
        {Path.basename(dir), File.read!(Path.join(dir, "tasks/main.yml"))}
      end

    assert roles != []

    for {role, tasks} <- roles do
      assert tasks =~ "name: release_ref",
             "role #{role} reads ops_center_release_ref without including release_ref"
    end

    plays =
      for file <- Path.wildcard(Path.join(@infra, "playbooks/*.yml")),
          play <- String.split(File.read!(file), ~r/^- name:/m),
          play =~ "ops_center_release_ref" do
        {Path.basename(file), play}
      end

    assert plays != []

    for {file, play} <- plays do
      assert play =~ "name: release_ref",
             "#{file}: play #{play |> String.split("\n") |> hd() |> String.trim()} reads the ref without release_ref"
    end
  end

  # A dry run (--check) is exactly when an operator wants to see which release
  # a run would use; Ansible skips modules in check mode unless told not to,
  # and the role then read "no answer" and refused.
  test "the lookup also runs in check mode (it only reads)" do
    tasks = File.read!(Path.join(@infra, "roles/release_ref/tasks/main.yml"))
    [lookup] = Regex.run(~r/- name: Ask the installation.*?(?=\n    - name:)/s, tasks)
    assert lookup =~ "ansible.builtin.uri:"
    assert lookup =~ ~r/^\s+check_mode: false$/m
  end

  defp reads_ref?(path), do: File.regular?(path) and File.read!(path) =~ "ops_center_release_ref"
end

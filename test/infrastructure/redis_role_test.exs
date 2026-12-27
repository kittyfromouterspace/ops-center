defmodule OpsCenter.Infrastructure.RedisRoleTest do
  @moduledoc """
  B-5085: static checks on the redis role's config template.
  """
  use ExUnit.Case, async: true

  # B-5410: ansible-playbook starts slowly on a loaded machine; the default
  # 60 s made the gate fail on unrelated changes.
  @moduletag timeout: 180_000

  @conf Path.expand("../../infrastructure/roles/redis/templates/redis.conf.j2", __DIR__)

  # Protected mode refuses every non-loopback client while `default` has no
  # password, and Redis binds the fc-bridge address: the ACL bootstrap, the
  # control plane and every guest would be refused (seen on the first fleet
  # run). Access control is the ACL users plus nftables.
  test "protected mode is off" do
    conf = File.read!(@conf)
    assert conf =~ ~r/^protected-mode no$/m
    refute conf =~ ~r/^protected-mode yes$/m
  end

  test "users live in the aclfile" do
    assert File.read!(@conf) =~ ~r{^aclfile /data/users\.acl$}m
  end

  @defaults Path.expand("../../infrastructure/roles/redis/defaults/main.yml", __DIR__)

  # B-50: job queues (BullMQ) need noeviction; volatile-lru may evict their TTL
  # keys under memory pressure. The policy is an inventory choice.
  test "the eviction policy is a role variable, volatile-lru unless set" do
    conf = File.read!(@conf)
    assert conf =~ ~r/^maxmemory-policy \{\{ redis_maxmemory_policy \}\}$/m
    refute conf =~ ~r/^maxmemory-policy [a-z-]+$/m
    assert File.read!(@defaults) =~ ~r/^redis_maxmemory_policy: "?volatile-lru"?$/m
  end

  @tasks Path.expand("../../infrastructure/roles/redis/tasks/main.yml", __DIR__)

  # ACL SAVE writes a temp file next to users.acl. The image hands /data to
  # its redis user (999) only at container start, so a role run that resets
  # the directory to root breaks every later ACL SAVE (seen on the first
  # fleet run: "Opening temp ACL file for ACL SAVE: Permission denied").
  test "the data directory belongs to the container's redis user" do
    task =
      @tasks
      |> YamlElixir.read_from_file!()
      |> Enum.find(&(&1["name"] == "Create redis data directory"))

    file = task["ansible.builtin.file"]
    assert to_string(file["owner"]) == "999"
    assert file["group"] == "{{ redis_container_gid }}"
  end

  @infra Path.expand("../../infrastructure", __DIR__)

  # B-31: a new Sentinel's first master. Every case that could lose data
  # (a data holder unreachable, two masters with data, split votes) must
  # come out `unknown`, so the play stops instead of guessing.
  @tag :tmp_dir
  test "a new Sentinel never guesses its first master", %{tmp_dir: dir} do
    vault = Path.join(dir, "no-vault.sh")
    File.write!(vault, "#!/bin/sh\necho unused\n")
    File.chmod!(vault, 0o700)

    if System.find_executable("ansible-playbook") == nil do
      IO.puts("ansible-playbook not installed: redis seed test skipped")
    else
      {out, code} =
        System.cmd("ansible-playbook", ["-i", "localhost,", "tests/redis_sentinel_seed.yml"],
          cd: @infra,
          stderr_to_stdout: true,
          env: [{"ANSIBLE_NOCOLOR", "1"}, {"ANSIBLE_VAULT_PASSWORD_FILE", vault}]
        )

      assert code == 0,
             "redis seed cases failed:\n" <>
               (out |> String.split("\n") |> Enum.take(-40) |> Enum.join("\n"))

      assert out =~ "redis sentinel seed cases behaved as expected"
    end
  end
end

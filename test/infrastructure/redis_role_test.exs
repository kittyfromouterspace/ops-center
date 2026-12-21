defmodule OpsCenter.Infrastructure.RedisRoleTest do
  @moduledoc """
  B-5085: static checks on the redis role's config template.
  """
  use ExUnit.Case, async: true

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
end

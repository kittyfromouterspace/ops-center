defmodule OpsCenter.Infrastructure.WitnessPlaybookInventoryTest do
  @moduledoc """
  The witness playbook carried a hand-kept list of core servers with their
  WireGuard public keys. A public key is not a secret, but a hand-kept copy
  goes stale (B-168: it once clobbered the live mesh) and in a public tree it
  names one operator's fleet. The peers come from the inventory instead.
  """
  use ExUnit.Case, async: true

  @playbook Path.expand(
              "../../../infrastructure/playbooks/setup-patroni-witness.yml",
              __DIR__
            )

  test "no WireGuard key is written into the playbook" do
    refute File.read!(@playbook) =~ ~r/[A-Za-z0-9+\/]{43}=/
  end

  test "the core servers are the inventory's compute hosts" do
    playbook = File.read!(@playbook)

    assert playbook =~
             ~r/raft_core_servers: "\{\{ groups\['compute'\] \| map\('extract', hostvars\) \| list \}\}"/

    assert playbook =~ "s.wireguard_public_key"
    assert playbook =~ "s.ansible_host"
  end
end

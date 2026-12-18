defmodule OpsCenter.ControlPlane.Convergers.HostFactActorlessReadTest do
  @moduledoc """
  B-767 regression. `HostFact`'s first policy is `authorize_if actor_present()`
  under `access_type :strict`, and a Converger tick runs with NO actor — so a bare
  `Ash.read(HostFact)` returns `{:error, %Ash.Error.Forbidden{}}` on EVERY tick.

  Both `HostStorage` (B-630) and `PatroniMember` (B-768) observe `HostFact`. Each
  treats an `observe/0` error as a skipped tick, so the failure mode is a Converger
  that is **permanently inert while looking exactly like a healthy one with nothing
  to report** — indistinguishable from correct shadow-mode silence. B-630 shipped
  with this bug and never once read a fact, right through the disk-full incident
  class it exists to back-stop; it was found on 2026-07-28 only by rpc'ing
  `observe/0` against production.

  This test pins the trap itself, so removing `authorize?: false` fails here rather
  than silently in prod.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.HostFact

  test "an actor-less read of HostFact is FORBIDDEN — the trap both convergers hit" do
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(HostFact)
  end

  test "the convergers' read (authorize?: false) succeeds without an actor" do
    assert {:ok, rows} = SafeRead.read(HostFact, authorize?: false)
    assert is_list(rows)
  end

  test "every Converger read of HostFact passes authorize?: false" do
    # A grep-level guard: the two observe/0 implementations are one line each, and
    # the whole bug is a missing option. Assert on the source so a future edit that
    # drops it fails loudly here.
    for path <- [
          "lib/ops_center/control_plane/convergers/host_storage.ex",
          "lib/ops_center/control_plane/convergers/patroni_member.ex"
        ] do
      source = File.read!(path)

      refute source =~ ~r/[^_.]read\(HostFact\)/,
             "#{path}: reads HostFact without opts — an actor-less tick will be Forbidden"

      assert source =~ ~r/read\(HostFact, authorize\?: false\)/,
             "#{path}: must read HostFact with authorize?: false"
    end
  end
end

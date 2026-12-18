defmodule OpsCenter.ControlPlane.PeerHealthTest do
  @moduledoc """
  B-1063 — `unreachable_since`, the fact `FuseboxPeerUnreachable` needs.

  That rule is page-tier and had never once fired, because it asked whether
  `checked_at` was older than two minutes. `checked_at` is re-stamped every
  probe whatever the outcome, so the question could only be answered "yes" when
  the probe itself had stopped — i.e. the rule was satisfiable only in the one
  situation where it could no longer observe anything. server4 was unreachable
  for 3.5 hours on 2026-09-03 and it stayed silent throughout.

  The property that matters is **stickiness**: the stamp must survive every
  subsequent bad probe so the measured duration grows, and must reset the moment
  the peer answers. A stamp that is refreshed on each tick is just `checked_at`
  under a new name, and would reintroduce the bug exactly.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.PeerHealth
  alias OpsCenter.ControlPlane.PeerHealth.Status

  @t0 ~U[2026-09-03 05:00:00Z]
  @t1 ~U[2026-09-03 05:00:30Z]
  @t2 ~U[2026-09-03 08:30:00Z]

  defp status(unreachable_since), do: %Status{server: "server4", unreachable_since: unreachable_since}

  test "the first bad probe stamps the start of the outage" do
    assert PeerHealth.unreachable_since(status(nil), :unreachable, @t0) == @t0
  end

  test "the stamp is sticky across later bad probes, so the duration grows" do
    # This is the whole fix. If it returned @t2 here, the rule would measure
    # ~0s of downtime on every tick and never cross its threshold.
    assert PeerHealth.unreachable_since(status(@t0), :unreachable, @t2) == @t0
  end

  test "a peer that answers clears the stamp" do
    assert PeerHealth.unreachable_since(status(@t0), :ok, @t2) == nil
  end

  test "recovery then a new outage starts a fresh clock" do
    cleared = PeerHealth.unreachable_since(status(@t0), :ok, @t1)
    assert PeerHealth.unreachable_since(status(cleared), :unreachable, @t2) == @t2
  end

  test "the pre-first-tick seed is not an outage" do
    # Statuses are seeded `:unknown` before the first probe; a fleet restart must
    # not read as every peer having just gone down.
    assert PeerHealth.unreachable_since(status(nil), :unknown, @t0) == nil
  end

  test "no previous status stamps now" do
    assert PeerHealth.unreachable_since(nil, :unreachable, @t0) == @t0
  end

  test "an errored probe is not treated as an outage stamp" do
    # `ping/1` returns `:error` when it raises. The rule matches `:unreachable`
    # only, so stamping on `:error` would leave a stamp nothing ever reads.
    assert PeerHealth.unreachable_since(status(nil), :error, @t0) == nil
  end
end

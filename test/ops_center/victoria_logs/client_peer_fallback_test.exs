defmodule OpsCenter.VictoriaLogs.ClientPeerFallbackTest do
  @moduledoc """
  B-1613 — a peer ops_center node that is not connected must not silently drop
  its host from a log fan-out: every peer host is queried over HTTP instead,
  and the gap is reported.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.VictoriaLogs.Client

  @peers [{"server5", "http://172.20.5.1:9428"}]

  test "a connected peer needs no fallback" do
    assert {[], []} = Client.peer_fallback([:"ops_center_x@10.10.1.213"], @peers)
  end

  test "an unconnected peer is queried over HTTP and the gap is reported" do
    assert {@peers, [{:peer_nodes_unconnected, msg}]} = Client.peer_fallback([], @peers)
    assert msg =~ "server5"
  end

  test "no peers configured means nothing to fall back to" do
    assert {[], []} = Client.peer_fallback([], [])
  end
end

defmodule OpsCenter.ApplicationTest do
  use ExUnit.Case, async: true

  describe "oban_opts/1 (B-088)" do
    test "a primary node elects its Oban leader over distributed Erlang, not the DB" do
      opts = OpsCenter.Application.oban_opts(false)

      # Oban.Peers.Database maintains leadership with periodic writes to
      # `oban_peers`, which crash on a read-only standby after a Patroni
      # failover (incident 2026-06-04). Global never touches the DB.
      assert Keyword.fetch!(opts, :peer) == Oban.Peers.Global
    end

    test "the peer is NEVER the DB-backed default" do
      opts = OpsCenter.Application.oban_opts(false)
      refute Keyword.get(opts, :peer) == Oban.Peers.Database
    end

    test "a node already in recovery at boot takes no leadership" do
      opts = OpsCenter.Application.oban_opts(true)
      assert Keyword.fetch!(opts, :peer) == false
    end

    test "preserves the rest of the Oban config (repo, queues)" do
      opts = OpsCenter.Application.oban_opts(false)
      assert Keyword.fetch!(opts, :repo) == OpsCenter.Repo
      assert Keyword.has_key?(opts, :queues)
    end
  end
end

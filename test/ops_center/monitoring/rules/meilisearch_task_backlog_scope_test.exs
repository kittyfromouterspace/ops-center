defmodule OpsCenter.Monitoring.Rules.MeilisearchTaskBacklogScopeTest do
  @moduledoc """
  B-833 — the enqueued-task queue is only that host's own work on the indexer.

  Serving hosts adopt the builder's index by ZFS clone, and Meilisearch keeps its
  task DB inside the data directory, so the clone carries the builder's queue
  verbatim. Reading it on a serving host reports someone else's backlog: not
  actionable there, triple-counted across the fleet, and overwritten by the next
  adoption.

  `async: false` — sets the `:meili_replication` application env, which
  `indexing_servers/0` reads globally.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Monitoring.Rules.MeilisearchTaskBacklog

  setup do
    prev = Application.get_env(:ops_center, :meili_replication, [])
    on_exit(fn -> Application.put_env(:ops_center, :meili_replication, prev) end)

    put = fn opts ->
      Application.put_env(:ops_center, :meili_replication, Keyword.merge(prev, opts))
    end

    {:ok, put: put}
  end

  describe "indexing_servers/0" do
    test "is the build server only — the live fleet shape", %{put: put} do
      # Production 2026-07-30: server7 indexes, server4/5 serve clones of its work.
      put.(
        build_server: "server7",
        serving_targets: [%{server: "server4"}, %{server: "server5"}]
      )

      assert MeilisearchTaskBacklog.indexing_servers() == ["server7"]
    end

    test "excludes serving hosts even when configured/typed differently", %{put: put} do
      put.(build_server: "server7", serving_targets: [%{"server" => "server4"}])
      refute "server4" in MeilisearchTaskBacklog.indexing_servers()
    end

    test "follows the build role when it MOVES, without a second edit", %{put: put} do
      # The role went server6 -> server7 while this ticket was open. Deriving from
      # MeiliReplication.build_server/0 (the same config the replication
      # controller steers by) is what makes that free.
      put.(build_server: "server6", serving_targets: [%{server: "server4"}])
      assert MeilisearchTaskBacklog.indexing_servers() == ["server6"]

      put.(build_server: "server7", serving_targets: [%{server: "server4"}])
      assert MeilisearchTaskBacklog.indexing_servers() == ["server7"]
    end

    test "a host that is somehow BOTH builder and serving target is not alerted", %{put: put} do
      # Ambiguous config -> its queue is partly inherited -> the safe reading is
      # silence. A missed backlog is recoverable; a permanently-wrong alert on a
      # host nobody can act on is what B-833 removed.
      put.(build_server: "server7", serving_targets: [%{server: "server7"}])
      assert MeilisearchTaskBacklog.indexing_servers() == []
    end

    test "no builder configured -> silent, not guessing", %{put: put} do
      put.(build_server: nil, serving_targets: [%{server: "server4"}])
      assert MeilisearchTaskBacklog.indexing_servers() == []
    end

    test "never returns the whole fleet — the pre-B-833 behaviour", %{put: put} do
      put.(
        build_server: "server7",
        serving_targets: [%{server: "server4"}, %{server: "server5"}]
      )

      servers = MeilisearchTaskBacklog.indexing_servers()

      for serving <- ~w(server4 server5) do
        refute serving in servers,
               """
               #{serving} is in the enqueued-task evaluation set.

               It adopts the builder's index by ZFS clone, so the queue it reports
               is the BUILDER's — non-actionable there and double-counted. See
               B-833; use MeiliActivationLag for the serving-side question.
               """
      end
    end
  end

  describe "the finding itself is unchanged" do
    test "still warns above 200 and criticals above 1000" do
      assert [%{severity: :warning}] = MeilisearchTaskBacklog.finding("server7", {:ok, 201})
      assert [%{severity: :critical}] = MeilisearchTaskBacklog.finding("server7", {:ok, 1001})
      assert MeilisearchTaskBacklog.finding("server7", {:ok, 200}) == []
      assert MeilisearchTaskBacklog.finding("server7", :unknown) == []
    end
  end
end

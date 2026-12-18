defmodule OpsCenter.Jobs.MeilisearchSyncCheckTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Jobs.MeilisearchSyncCheck, as: Check

  describe "lag_decision/2" do
    test "healthy when server2 is within 5% of server1" do
      assert Check.lag_decision(10_000, 9_800) == :healthy
    end

    test "healthy when server2 is ahead (negative lag clamps to 0)" do
      assert Check.lag_decision(10_000, 10_500) == :healthy
    end

    test "warning at the 5% boundary" do
      assert Check.lag_decision(10_000, 9_500) == {:alert, :warning, 5.0}
    end

    test "warning between 5% and 10%" do
      assert Check.lag_decision(10_000, 9_400) == {:alert, :warning, 6.0}
    end

    test "critical at the 10% boundary" do
      assert Check.lag_decision(10_000, 9_000) == {:alert, :critical, 10.0}
    end

    test "critical beyond 10%" do
      assert Check.lag_decision(10_000, 8_000) == {:alert, :critical, 20.0}
    end

    test "a down server2 (0 docs) against a populated server1 is critical, not skipped" do
      # The exact failure the check exists to catch — must NOT be masked.
      assert Check.lag_decision(50_000, 0) == {:alert, :critical, 100.0}
    end

    test "skips when both servers are below the absolute-minimum doc floor" do
      assert {:skip, _} = Check.lag_decision(900, 850)
    end

    test "skips when server1 reports 0 docs (degenerate / fresh index — no 100% alert)" do
      assert {:skip, _} = Check.lag_decision(0, 5_000)
    end
  end

  describe "digest_divergence/1 (cross-node convergence)" do
    test "identical digests → zero divergence" do
      d = %{"total" => 100, "jurisdiction" => %{"us" => 80, "wo" => 20}}
      r = Check.digest_divergence([{"server4", d}, {"server5", d}])
      assert r.worst_divergence == 0.0
    end

    test "a node missing a whole bucket surfaces as the worst facet/bucket" do
      a = %{"total" => 100, "jurisdiction" => %{"us" => 80, "wo" => 20}}
      b = %{"total" => 20, "jurisdiction" => %{"wo" => 20}}
      r = Check.digest_divergence([{"server4", a}, {"server5", b}])
      # server5 has 0 `us` docs vs server4's 80 → 100% divergence on jurisdiction=us
      assert r.worst_divergence == 1.0
      assert r.worst_facet == "jurisdiction"
      assert r.worst_bucket == "us"
      assert r.worst_counts == %{"server4" => 80, "server5" => 0}
    end

    test "partial lag on one bucket → proportional divergence" do
      a = %{"total" => 100, "status" => %{"registered" => 100}}
      b = %{"total" => 90, "status" => %{"registered" => 90}}
      r = Check.digest_divergence([{"server4", a}, {"server5", b}])
      assert_in_delta r.worst_divergence, 0.10, 0.0001
    end

    test "single node is degenerate (no peer to diverge from)" do
      r = Check.digest_divergence([{"server4", %{"total" => 100}}])
      assert r.worst_divergence == 0.0
    end

    test "a per-shard digest surfaces the lagging shard (B-451, the 2026-07-02 incident)" do
      # The real numbers: server4 held 26k of docs_br vs server5's 3.8M.
      # The digest is now keyed by shard uid, so the worst divergence must name
      # that shard — the signal the empty-monolith read never produced.
      s5 = %{
        "total" => 16_830_885,
        "shard" => %{"docs_br" => 3_845_773, "docs_us" => 12_985_112}
      }

      s4 = %{
        "total" => 12_530_581,
        "shard" => %{"docs_br" => 26_224, "docs_us" => 12_504_357}
      }

      r = Check.digest_divergence([{"server5", s5}, {"server4", s4}])
      assert r.worst_facet == "shard"
      assert r.worst_bucket == "docs_br"
      assert r.worst_divergence > 0.99
    end

    test "a node missing one shard (others matching) is 100% divergent on it" do
      # server4 has docs_us but never received docs_eu; the
      # matching shard keeps total divergence (0.5) below the missing shard (1.0),
      # so the shard is unambiguously the worst signal.
      s5 = %{"total" => 200, "shard" => %{"docs_eu" => 100, "docs_us" => 100}}
      s4 = %{"total" => 100, "shard" => %{"docs_us" => 100}}
      r = Check.digest_divergence([{"server5", s5}, {"server4", s4}])
      assert r.worst_facet == "shard"
      assert r.worst_bucket == "docs_eu"
      assert r.worst_divergence == 1.0
    end
  end

  describe "FirecrackerManager.fc_bridge_ip/1 (sync-check addressing)" do
    test "returns each server's fc-bridge IP, not the WireGuard tunnel IP" do
      # Regression guard for the original bug: server2 was queried at the WG IP
      # (10.80.2.1), which the Meilisearch container does not listen on. The
      # container binds the fc-bridge IP.
      assert FirecrackerManager.fc_bridge_ip("server1") == "172.20.1.1"
      assert FirecrackerManager.fc_bridge_ip("server2") == "172.20.2.1"

      refute FirecrackerManager.fc_bridge_ip("server2") ==
               FirecrackerManager.wireguard_ip("server2")
    end
  end

  describe "serving_stats/1 — the serving set (B-1925)" do
    @stats %{
      "docs" => %{"numberOfDocuments" => 0, "isIndexing" => false},
      "tail_meta" => %{"numberOfDocuments" => 1, "isIndexing" => false},
      "docs_is" => %{"numberOfDocuments" => 59_854, "isIndexing" => false},
      "gold_is" => %{"numberOfDocuments" => 83_920, "isIndexing" => true},
      "l1_at" => %{"numberOfDocuments" => 20_618, "isIndexing" => false}
    }

    test "counts legacy shards AND gold projections, nothing else" do
      assert %{doc_count: 143_774, shard_counts: counts} = Check.serving_stats(@stats)
      assert counts |> Map.keys() |> Enum.sort() == ["docs_is", "gold_is"]
    end

    test "a gold projection that is indexing makes the node indexing" do
      assert %{is_indexing: true} = Check.serving_stats(@stats)
    end

    test "a legacy shard deleted on EVERY node (B-1918) raises no divergence" do
      after_delete = Map.delete(@stats, "docs_is")
      a = Check.serving_stats(after_delete)
      b = Check.serving_stats(after_delete)

      digest = fn stats -> %{"total" => stats.doc_count, "shard" => stats.shard_counts} end

      assert %{worst_divergence: +0.0} =
               Check.digest_divergence([{"server4", digest.(a)}, {"server5", digest.(b)}])
    end

    test "a legacy shard still present on ONE node is divergence — the truth mid-rollout" do
      a = Check.serving_stats(@stats)
      b = Check.serving_stats(Map.delete(@stats, "docs_is"))
      digest = fn stats -> %{"total" => stats.doc_count, "shard" => stats.shard_counts} end

      assert %{worst_divergence: div} =
               Check.digest_divergence([{"server4", digest.(a)}, {"server5", digest.(b)}])

      assert div > 0.02
    end
  end
end

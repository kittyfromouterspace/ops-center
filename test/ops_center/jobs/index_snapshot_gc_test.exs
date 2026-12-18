defmodule OpsCenter.Jobs.IndexSnapshotGcTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.IndexSnapshotGc

  defp row(hash, days_ago) do
    %{
      artifact_hash: hash,
      inserted_at: DateTime.shift(DateTime.utc_now(), day: -days_ago)
    }
  end

  describe "retention_split/2 (pure)" do
    test "keeps the newest N, deletes the rest" do
      rows = for d <- 0..9, do: row("h#{d}", d)
      {keep, delete} = IndexSnapshotGc.retention_split(Enum.shuffle(rows), 7)

      assert Enum.map(keep, & &1.artifact_hash) == ~w(h0 h1 h2 h3 h4 h5 h6)
      assert Enum.map(delete, & &1.artifact_hash) == ~w(h7 h8 h9)
    end

    test "fewer rows than the window deletes nothing — this is the COUNT half only" do
      # Retention_split is deliberately count-only; on its own it pins a dead
      # producer's tail forever (B-860). The age bound lives in expired/4.
      rows = [row("only", 400)]
      assert {[_], []} = IndexSnapshotGc.retention_split(rows, 7)
    end

    test "empty input" do
      assert {[], []} = IndexSnapshotGc.retention_split([], 7)
    end
  end

  describe "expired/4 (pure) — B-860 age bound" do
    setup do: %{now: DateTime.utc_now()}

    test "a healthy daily producer is unaffected: age never binds inside the count window", %{
      now: now
    } do
      # 10 daily rows, keep 7, max age 14d — the 7 kept span 6 days, well inside
      # the bound. Identical output to the old count-only behaviour.
      rows = for d <- 0..9, do: row("h#{d}", d)

      assert rows
             |> Enum.shuffle()
             |> IndexSnapshotGc.expired(7, 14, now)
             |> Enum.map(& &1.artifact_hash)
             |> Enum.sort() ==
               ~w(h7 h8 h9)
    end

    test "THE REGRESSION: a dead producer's tail drains instead of pinning forever", %{now: now} do
      # Exactly 2026-07-31: the B-094 producer stopped, leaving 4 rows. The count
      # bound alone deletes NOTHING (4 <= 7) and 134 GB sat for 27 days.
      rows = for d <- [27, 28, 29, 31], do: row("dead#{d}", d)

      assert {_, []} = IndexSnapshotGc.retention_split(rows, 7)
      assert rows |> IndexSnapshotGc.expired(7, 14, now) |> length() == 4
    end

    test "the newest row is NOT exempt once it is older than the bound", %{now: now} do
      rows = [row("stale_baseline", 30)]
      assert [%{artifact_hash: "stale_baseline"}] = IndexSnapshotGc.expired(rows, 7, 14, now)
    end

    test "a fresh single row survives", %{now: now} do
      assert IndexSnapshotGc.expired([row("fresh", 1)], 7, 14, now) == []
    end

    test "cut_at wins over inserted_at when both are present", %{now: now} do
      # A row backfilled today for a snapshot cut a month ago is old by cut_at.
      backfilled = %{artifact_hash: "b", inserted_at: now, cut_at: DateTime.shift(now, day: -30)}
      assert [%{artifact_hash: "b"}] = IndexSnapshotGc.expired([backfilled], 7, 14, now)
    end

    test "a row with no usable timestamp is kept, never silently destroyed", %{now: now} do
      assert IndexSnapshotGc.expired(
               [%{artifact_hash: "n", inserted_at: nil, cut_at: nil}],
               7,
               14,
               now
             ) == []
    end

    test "no double-counting when a row breaches both bounds", %{now: now} do
      rows = for d <- 0..9, do: row("h#{d}", d * 10)
      out = IndexSnapshotGc.expired(rows, 7, 14, now)
      assert length(Enum.uniq_by(out, & &1.artifact_hash)) == length(out)
    end

    test "empty input" do
      assert IndexSnapshotGc.expired([], 7, 14, DateTime.utc_now()) == []
    end
  end

  describe "orphans/2 (pure) — B-860 files with no row" do
    test "keeps claimed hashes, returns only the unclaimed" do
      known = MapSet.new(~w(aaa bbb))

      assert IndexSnapshotGc.orphans(~w(aaa.snapshot bbb.snapshot ccc.snapshot), known) ==
               ~w(ccc.snapshot)
    end

    test "an empty row set makes every aged file an orphan (a genuinely empty table)" do
      # Safe because find already applied the -mtime floor; callers only reach
      # here on a SUCCESSFUL read, so this is never 'the DB was unreachable'.
      assert IndexSnapshotGc.orphans(~w(a.snapshot b.snapshot), MapSet.new()) ==
               ~w(a.snapshot b.snapshot)
    end

    test "nothing on disk yields nothing to remove" do
      assert IndexSnapshotGc.orphans([], MapSet.new(~w(aaa))) == []
    end

    test "every file claimed yields nothing to remove" do
      assert IndexSnapshotGc.orphans(~w(aaa.snapshot), MapSet.new(~w(aaa))) == []
    end
  end

  describe "rm_targets/2 (pure) — B-254 decommissioned-server skip" do
    test "drops :offline servers (server1/server2) so they can't stall GC" do
      # The pre-decommission rows that piled up: present_on_servers still lists
      # the dead boxes; only the live ones should be RPC-deleted.
      assert IndexSnapshotGc.rm_targets(
               ["server4", "server1", "server2", "server5"],
               ["server4", "server5"]
             ) == ["server4", "server5"]
    end

    test "a snapshot recorded ONLY on dead servers yields no targets (row safe to destroy)" do
      assert IndexSnapshotGc.rm_targets(["server1", "server2"], ["server4", "server5"]) == []
    end

    test "nil present_on_servers is treated as empty" do
      assert IndexSnapshotGc.rm_targets(nil, ["server4", "server5"]) == []
    end

    test "all-live present_on_servers is unchanged" do
      assert IndexSnapshotGc.rm_targets(["server4", "server5"], ["server4", "server5"]) ==
               ["server4", "server5"]
    end
  end
end

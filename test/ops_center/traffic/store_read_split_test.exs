defmodule OpsCenter.Traffic.StoreReadSplitTest do
  @moduledoc """
  B-5196 step 3: traffic page reads split at `Store.fresh_cutoff/2`. History
  reads through `ReadRepo` (the read replica when it runs); the window the
  rollup and the folds still rewrite reads from `Repo`, so a page re-read
  right after a rollup broadcast never misses the new bucket.

  Not async: the routing test starts a named `ReplicaRepo`.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ReplicaRepo
  alias OpsCenter.Repo
  alias OpsCenter.Traffic.Aggregate
  alias OpsCenter.Traffic.Store

  @slug "rsplit"
  @salt Aggregate.daily_salt(String.duplicate("k", 64), ~D[2026-11-29])
  @now ~U[2026-11-29 12:02:13Z]

  defp line(attrs) do
    Map.merge(
      %{
        frontend: "ft_https~",
        backend: "be_" <> @slug,
        slot: "s4",
        method: "GET",
        path: "/post/1",
        query: nil,
        status: 200,
        bytes: 100,
        ta_ms: 50,
        tr_ms: 40,
        captured?: true,
        user_agent: "Mozilla/5.0 Firefox/133",
        client_ip: "198.51.100.1",
        referer: nil,
        country: "NZ"
      },
      Map.new(attrs)
    )
  end

  defp write_bucket(bucket, lines) do
    {rows, visitors} = Aggregate.build(lines, bucket, salt: @salt)
    :ok = Store.replace_bucket(bucket, rows, visitors)
  end

  # Long before the range: the cutoff is before `from`, so the whole range
  # is read from the primary in one query: the unsplit reference.
  @unsplit ~U[2000-01-01 00:00:00Z]

  describe "fresh_cutoff/2" do
    test "covers what the rollup and the folds still rewrite, with margin" do
      assert Store.fresh_cutoff(:five_min, @now) == ~U[2026-11-29 11:30:00Z]
      assert Store.fresh_cutoff(:hourly, @now) == ~U[2026-11-29 09:00:00Z]
      assert Store.fresh_cutoff(:daily, @now) == ~U[2026-11-27 00:00:00Z]
    end

    test "is at or before the oldest bucket a rollup pass rewrites" do
      [oldest | _] = OpsCenter.Traffic.due_buckets(@now)
      assert DateTime.before?(Store.fresh_cutoff(:five_min, @now), oldest)
    end
  end

  describe "a range across the cutoff, without a replica" do
    setup do
      # 11:00 and 11:20 are history at @now (cutoff 11:30); 11:40 and 11:55 are fresh.
      write_bucket(~U[2026-11-29 11:00:00Z], [
        line(path: "/old", ta_ms: 10),
        line(path: "/old", ta_ms: 10),
        line(path: "/both", ta_ms: 900)
      ])

      write_bucket(~U[2026-11-29 11:20:00Z], [line(path: "/old", ta_ms: 20)])

      write_bucket(~U[2026-11-29 11:40:00Z], [
        line(path: "/new", ta_ms: 30),
        line(path: "/both", ta_ms: 100),
        line(path: "/both", ta_ms: 100)
      ])

      write_bucket(~U[2026-11-29 11:55:00Z], [
        line(path: "/new", ta_ms: 40),
        line(path: "/both", ta_ms: 2_000),
        line(path: "/both", ta_ms: 50)
      ])

      %{from: ~U[2026-11-29 10:00:00Z], to: ~U[2026-11-29 12:00:00Z]}
    end

    test "series returns the unsplit rows, in bucket order", %{from: from, to: to} do
      split = Store.series(:five_min, @slug, ["total", "route"], from, to, now: @now)
      whole = Store.series(:five_min, @slug, ["total", "route"], from, to, now: @unsplit)

      assert length(split) > 4
      assert split == whole
      assert Enum.map(split, & &1.bucket) == Enum.sort(Enum.map(split, & &1.bucket), DateTime)
    end

    test "series for every project (slug nil) returns the unsplit rows", %{from: from, to: to} do
      assert Store.series(:five_min, nil, ["total"], from, to, now: @now) ==
               Store.series(:five_min, nil, ["total"], from, to, now: @unsplit)
    end

    test "runs returns the unsplit rows", %{from: from, to: to} do
      split = Store.runs(:five_min, from, to, now: @now)
      assert length(split) == 4
      assert split == Store.runs(:five_min, from, to, now: @unsplit)
    end

    test "top merges per-key sums across the cutoff", %{from: from, to: to} do
      for opts <- [[], [order: :time_ms], [limit: 1], [limit: 2, order: :time_ms]] do
        split = Store.top(:five_min, @slug, "route", from, to, [now: @now] ++ opts)
        whole = Store.top(:five_min, @slug, "route", from, to, [now: @unsplit] ++ opts)
        assert split == whole, "top differs for #{inspect(opts)}"
      end

      # "/both" leads only once both parts are added: 1 + 4 requests.
      assert [%{key: "/both", requests: 5} | _] =
               Store.top(:five_min, @slug, "route", from, to, now: @now)
    end

    test "a range entirely on one side matches too", %{from: from} do
      hist_to = ~U[2026-11-29 11:30:00Z]

      assert Store.top(:five_min, @slug, "route", from, hist_to, now: @now) ==
               Store.top(:five_min, @slug, "route", from, hist_to, now: @unsplit)

      assert Store.series(:five_min, @slug, ["total"], hist_to, ~U[2026-11-29 12:00:00Z], now: @now) ==
               Store.series(:five_min, @slug, ["total"], hist_to, ~U[2026-11-29 12:00:00Z], now: @unsplit)
    end
  end

  describe "routing, with a stand-in replica" do
    # The stand-in is the test database outside the sandbox: it cannot see
    # rows this test writes inside its sandbox transaction. So a bucket read
    # from the replica is missing, and one read from the primary is there.
    test "history reads from the replica, the fresh window from the primary" do
      write_bucket(~U[2026-11-29 11:00:00Z], [line(path: "/old")])
      write_bucket(~U[2026-11-29 11:45:00Z], [line(path: "/new")])

      start_supervised!(
        {ReplicaRepo,
         Repo.config()
         |> Keyword.take([:username, :password, :hostname, :port, :database, :types])
         |> Keyword.put(:pool_size, 1)}
      )

      from = ~U[2026-11-29 10:00:00Z]
      to = ~U[2026-11-29 12:00:00Z]

      buckets =
        :five_min
        |> Store.series(@slug, ["total"], from, to, now: @now)
        |> Enum.map(& &1.bucket)

      assert buckets == [~U[2026-11-29 11:45:00Z]]

      assert [%{key: "/new"}] = Store.top(:five_min, @slug, "route", from, to, now: @now)
      assert [%{bucket: ~U[2026-11-29 11:45:00Z]}] = Store.runs(:five_min, from, to, now: @now)
    end
  end
end

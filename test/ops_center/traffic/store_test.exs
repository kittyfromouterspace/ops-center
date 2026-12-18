defmodule OpsCenter.Traffic.StoreTest do
  @moduledoc """
  B-3237: the partitioned rollup tables — idempotent bucket replacement,
  SQL folds, partition creation/expiry and the visitor-retention guard.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Repo
  alias OpsCenter.Traffic.Aggregate
  alias OpsCenter.Traffic.Store

  @salt Aggregate.daily_salt(String.duplicate("k", 64), ~D[2026-11-29])

  defp line(attrs) do
    Map.merge(
      %{
        frontend: "ft_https~",
        backend: "be_blog",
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

  defp write_bucket(bucket, lines, opts \\ []) do
    {rows, visitors} = Aggregate.build(lines, bucket, Keyword.put_new(opts, :salt, @salt))
    :ok = Store.replace_bucket(bucket, rows, visitors)
  end

  defp total(grain, slug, bucket) do
    grain
    |> Store.series(slug, ["total"], bucket, DateTime.shift(bucket, second: 1))
    |> List.first()
  end

  test "replacing a bucket twice does not double count" do
    b = ~U[2026-11-29 10:00:00Z]
    write_bucket(b, [line(%{}), line(%{})])
    write_bucket(b, [line(%{}), line(%{})])

    assert total(:five_min, "blog", b).requests == 2
  end

  test "a re-collected bucket drops keys that fell out of it" do
    b = ~U[2026-11-29 10:00:00Z]
    write_bucket(b, [line(path: "/gone")])
    write_bucket(b, [line(path: "/kept")])

    keys =
      :five_min
      |> Store.series("blog", ["route"], b, DateTime.shift(b, second: 1))
      |> Enum.map(& &1.key)

    assert keys == ["/kept"]
  end

  test "an hour folds from its 5-minute buckets: exact sums, exact uniques, complete only with 12 runs" do
    hour = ~U[2026-11-29 10:00:00Z]
    now = ~U[2026-11-29 11:07:00Z]

    for i <- 0..11 do
      write_bucket(DateTime.shift(hour, minute: i * 5), [
        line(client_ip: "198.51.100.1", ta_ms: 50),
        line(client_ip: "198.51.100.#{i + 2}", ta_ms: 150)
      ])
    end

    assert :ok = Store.fold_hour(hour, now)

    t = total(:hourly, "blog", hour)
    assert t.requests == 24
    assert t.time_ms == 12 * 200
    # one returning visitor + 12 distinct others, counted once each for the hour
    assert t.uniques == 13
    refute t.partial

    assert [%{key: "complete", partial: false}] =
             Store.runs(:hourly, hour, DateTime.shift(hour, second: 1))
  end

  test "an hour with missing buckets folds as partial" do
    hour = ~U[2026-11-29 10:00:00Z]
    write_bucket(hour, [line(%{})])

    assert :ok = Store.fold_hour(hour, ~U[2026-11-29 11:07:00Z])
    assert total(:hourly, "blog", hour).partial
  end

  test "a day folds from its hours, and re-folding replaces it" do
    day = ~U[2026-11-29 00:00:00Z]
    now = ~U[2026-11-29 23:30:00Z]

    for h <- [0, 1] do
      hour = DateTime.shift(day, hour: h)
      write_bucket(hour, [line(%{}), line(client_ip: "198.51.100.9")])
      :ok = Store.fold_hour(hour, now)
    end

    assert :ok = Store.fold_day(day, now)
    assert :ok = Store.fold_day(day, now)

    t = total(:daily, "blog", day)
    assert t.requests == 4
    assert t.uniques == 2
    # 2 of 24 hours collected: the day is in progress / incomplete
    assert t.partial
  end

  test "a fold refuses a bucket whose visitor ids are already pruned" do
    assert {:error, :beyond_visitor_retention} =
             Store.fold_hour(~U[2026-11-20 10:00:00Z], ~U[2026-11-29 10:00:00Z])

    assert {:error, :beyond_visitor_retention} =
             Store.fold_day(~U[2026-11-20 00:00:00Z], ~U[2026-11-29 10:00:00Z])
  end

  describe "partitions" do
    test "ensure_partitions creates day and month partitions ahead, idempotently" do
      now = ~U[2026-11-29 10:00:00Z]
      assert Store.ensure_partitions(now) == []
      assert Store.ensure_partitions(now) == []

      days = Store.partitions("traffic_5m", ~r/^traffic_5m_p\d{8}$/)
      assert "traffic_5m_p20261128" in days
      assert "traffic_5m_p20261202" in days

      months = Store.partitions("traffic_hourly", ~r/^traffic_hourly_p\d{6}$/)
      assert "traffic_hourly_p202611" in months
      assert "traffic_hourly_p202612" in months
    end

    test "rows land in their day partition, not the default" do
      now = ~U[2026-11-29 10:00:00Z]
      Store.ensure_partitions(now)
      write_bucket(~U[2026-11-29 10:00:00Z], [line(%{})])

      assert %{"traffic_5m" => 0} = Store.default_partition_rows()

      %{rows: [[n]]} = Repo.query!("SELECT count(*) FROM traffic_5m_p20261129")
      assert n > 0
    end

    test "drop_expired drops only partitions past retention, never the default" do
      Store.ensure_day_partition(~D[2026-10-01])
      Store.ensure_day_partition(~D[2026-11-29])

      dropped = Store.drop_expired(~U[2026-11-29 10:00:00Z])

      assert "traffic_5m_p20261001" in dropped
      refute "traffic_5m_p20261129" in dropped
      assert Store.partitions("traffic_5m", ~r/_default$/) == ["traffic_5m_default"]
    end

    test "drop_expired prunes visitor ids older than 48 h" do
      old = ~U[2026-11-26 10:00:00Z]
      write_bucket(old, [line(%{})])

      Store.drop_expired(~U[2026-11-29 10:00:00Z])

      %{rows: [[n]]} = Repo.query!("SELECT count(*) FROM traffic_visitors")
      assert n == 0
    end
  end

  test "top/6 ranks keys by requests or by time spent" do
    b = ~U[2026-11-29 10:00:00Z]

    write_bucket(b, [
      line(path: "/many", ta_ms: 1),
      line(path: "/many", ta_ms: 1),
      line(path: "/many", ta_ms: 1),
      line(path: "/slow", ta_ms: 5_000)
    ])

    to = DateTime.shift(b, minute: 5)
    assert [%{key: "/many"} | _] = Store.top(:five_min, "blog", "route", b, to)

    assert [%{key: "/slow", time_ms: 5_000} | _] =
             Store.top(:five_min, "blog", "route", b, to, order: :time_ms)
  end
end

defmodule OpsCenter.Traffic.AggregateTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Traffic.Aggregate

  @bucket ~U[2026-11-29 10:05:00Z]
  @salt Aggregate.daily_salt(String.duplicate("k", 64), ~D[2026-11-29])

  defp line(attrs) do
    Map.merge(
      %{
        frontend: "ft_https~",
        backend: "be_example_app",
        slot: "s4",
        method: "GET",
        path: "/search",
        query: nil,
        status: 200,
        bytes: 1_000,
        ta_ms: 100,
        tr_ms: 90,
        captured?: true,
        user_agent: "Mozilla/5.0 Chrome/131",
        client_ip: "203.0.113.1",
        referer: nil,
        country: "DE"
      },
      Map.new(attrs)
    )
  end

  defp row(rows, slug, kind, key), do: Enum.find(rows, &(&1.project_slug == slug and &1.kind == kind and &1.key == key))

  test "totals, class split and latency for one project" do
    lines = [
      line(ta_ms: 100),
      line(ta_ms: 300, status: 500, client_ip: "203.0.113.2"),
      line(path: "/live/websocket", ta_ms: 60_000),
      line(user_agent: "Googlebot/2.1"),
      line(path: "/health")
    ]

    {rows, visitors} = Aggregate.build(lines, @bucket, salt: @salt)

    total = row(rows, "example_app", "total", "all")
    # excluded (/health) is not counted; bot + live are
    assert total.requests == 4
    assert total.s2xx == 3 and total.s5xx == 1
    assert total.bytes == 4_000
    # latency + time spent from HUMAN requests only — the 60 s websocket must not count
    assert total.time_ms == 400
    assert total.p50_ms == 100
    assert total.p95_ms == 300
    assert total.uniques == 2

    assert row(rows, "example_app", "class", "human").requests == 2
    assert row(rows, "example_app", "class", "bot").requests == 1
    assert row(rows, "example_app", "class", "live").requests == 1
    assert row(rows, "example_app", "class", "excluded").requests == 1

    assert length(visitors) == 2

    assert Enum.all?(
             visitors,
             &(byte_size(&1.client_hash) == 16 and &1.hour == ~U[2026-11-29 10:00:00Z])
           )
  end

  test "rows never carry a raw IP or User-Agent" do
    {rows, visitors} = Aggregate.build([line(%{})], @bucket, salt: @salt)
    dump = inspect({rows, visitors})
    refute dump =~ "203.0.113.1"
    refute dump =~ "Chrome"
  end

  test "the same visitor is one id within a day and a different id the next day" do
    a = Aggregate.visitor_hash(@salt, "203.0.113.1", "UA")
    assert a == Aggregate.visitor_hash(@salt, "203.0.113.1", "UA")

    next_day = Aggregate.daily_salt(String.duplicate("k", 64), ~D[2026-11-30])
    refute a == Aggregate.visitor_hash(next_day, "203.0.113.1", "UA")
  end

  test "no salt → no visitor ids at all" do
    assert {_rows, []} = Aggregate.build([line(%{})], @bucket, salt: nil)
  end

  test "routes are normalised and ranked; referrers drop self-referrals; countries are counted" do
    lines =
      for(i <- 1..5, do: line(path: "/marks/#{i}", referer: "https://www.google.com/")) ++
        [line(path: "/about", referer: "https://app.example.com/", country: "ES")]

    {rows, _} =
      Aggregate.build(lines, @bucket,
        salt: @salt,
        own_hosts: %{"example_app" => ["app.example.com"]}
      )

    assert row(rows, "example_app", "route", "/marks/:id").requests == 5
    assert row(rows, "example_app", "route", "/about").requests == 1
    assert row(rows, "example_app", "referrer", "google.com").requests == 5
    refute row(rows, "example_app", "referrer", "app.example.com")
    assert row(rows, "example_app", "country", "DE").requests == 5
    assert row(rows, "example_app", "country", "ES").requests == 1
  end

  test "lines split by project and server slot; unknown backends are unattributed" do
    lines = [
      line(%{}),
      line(slot: "s5"),
      line(backend: "be_blog"),
      line(backend: "ft_https", path: "/x")
    ]

    {rows, _} = Aggregate.build(lines, @bucket, salt: @salt)

    assert row(rows, "example_app", "slot", "s4").requests == 1
    assert row(rows, "example_app", "slot", "s5").requests == 1
    assert row(rows, "blog", "total", "all").requests == 1
    assert row(rows, "unattributed", "class", "excluded").requests == 1
  end

  test "every row carries the bucket's partial flag, and a fleet run row records it" do
    {rows, _} = Aggregate.build([line(%{})], @bucket, partial: true, salt: @salt)

    assert Enum.all?(rows, & &1.partial)
    run = row(rows, "_fleet", "run", "partial")
    assert run.requests == 1
  end

  test "an empty bucket still records a complete run with no project rows" do
    assert {[run], []} = Aggregate.build([], @bucket, salt: @salt)
    assert %{project_slug: "_fleet", kind: "run", key: "complete", requests: 0} = run
  end

  test "percentile/2 is nearest-rank" do
    assert Aggregate.percentile([], 0.95) == nil
    assert Aggregate.percentile([1], 0.95) == 1
    assert Aggregate.percentile(Enum.to_list(1..100), 0.95) == 95
    assert Aggregate.percentile(Enum.to_list(1..100), 0.5) == 50
  end
end

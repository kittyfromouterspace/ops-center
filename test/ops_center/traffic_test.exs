defmodule OpsCenter.TrafficTest do
  @moduledoc """
  B-3239..B-3241 end to end: a stubbed per-host VictoriaLogs read → parse →
  classify → aggregate → store, then the Mission Control and project reads.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Traffic

  @bucket ~U[2026-11-29 10:05:00Z]

  defp msg(peer, backend, status, path, caps) do
    caps_block = if caps, do: "{#{caps}} ", else: ""

    "#{peer}:4242 [29/Nov/2026:10:06:00.000] ft_https~ #{backend}/s4 0/0/1/20/25 #{status} 500 - - --NI 1/1/0/0/0 0/0 " <>
      caps_block <> ~s|"GET #{path} HTTP/1.1"|
  end

  defp entry(time, m), do: %{"_time" => time, "_msg" => m}

  # The collector queries hosts from Tasks, so the stub must report to the
  # TEST process, not to `self()` (which is the task).
  defp stub(by_host) do
    test_pid = self()

    fn host, "app_name:haproxy", opts ->
      send(test_pid, {:queried, host, opts})
      Map.fetch!(by_host, host)
    end
  end

  describe "rollup_bucket/2" do
    test "collects every HAProxy host, de-duplicates double-shipped lines, keeps only the window" do
      browser = "app.example.com|203.0.113.7|DE||Mozilla/5.0 Firefox/133"
      line = msg("162.158.1.1", "be_example_app", 200, "/search", browser)

      by_host = %{
        "server4" => {:ok, [entry("2026-11-29T10:06:00Z", line), entry("2026-11-29T10:06:00Z", line)]},
        "server5" =>
          {:ok,
           [
             entry(
               "2026-11-29T10:07:30Z",
               msg("162.158.1.2", "be_example_app", 503, "/search", browser)
             ),
             # outside [10:05, 10:10) — must be ignored
             entry("2026-11-29T10:10:00Z", line),
             entry("2026-11-29T10:08:00Z", "Server be_example_app/s4 is UP")
           ]}
      }

      assert {:ok, summary} =
               Traffic.rollup_bucket(@bucket,
                 hosts: ["server4", "server5"],
                 query_fun: stub(by_host)
               )

      assert summary.lines == 2
      assert summary.unparsed == 1
      refute summary.partial

      assert_received {:queried, "server4", opts}
      assert opts[:start] == "2026-11-29T10:05:00Z"
      assert opts[:end] == "2026-11-29T10:10:00Z"
      assert_received {:queried, "server5", _}

      [total] =
        Traffic.Store.series(
          :five_min,
          "example_app",
          ["total"],
          @bucket,
          DateTime.shift(@bucket, second: 1)
        )

      assert total.requests == 2
      assert total.s5xx == 1
      assert total.uniques == 1
    end

    test "a failed host makes the bucket partial instead of a smaller true number" do
      by_host = %{
        "server4" => {:ok, [entry("2026-11-29T10:06:00Z", msg("1.1.1.1", "be_blog", 200, "/", nil))]},
        "server5" => {:error, {:http, 401, "unauthorized"}}
      }

      assert {:ok, %{partial: true, errors: [{"server5", _}]}} =
               Traffic.rollup_bucket(@bucket,
                 hosts: ["server4", "server5"],
                 query_fun: stub(by_host)
               )

      assert [%{partial: true}] =
               Traffic.Store.runs(:five_min, @bucket, DateTime.shift(@bucket, second: 1))
    end

    test "no known HAProxy host is partial, not an empty-but-complete bucket" do
      assert {:ok, %{partial: true, lines: 0}} =
               Traffic.rollup_bucket(@bucket, hosts: [], query_fun: stub(%{}))
    end

    test "a host that hit the line limit is marked truncated" do
      lines = List.duplicate(entry("2026-11-29T10:06:00Z", "x"), 20_000)

      assert {:ok, %{partial: true, truncated: ["server4"]}} =
               Traffic.rollup_bucket(@bucket,
                 hosts: ["server4"],
                 query_fun: stub(%{"server4" => {:ok, lines}})
               )
    end
  end

  describe "due_buckets/1" do
    test "the last two CLOSED 5-minute buckets" do
      assert Traffic.due_buckets(~U[2026-11-29 10:11:12Z]) == [
               ~U[2026-11-29 10:00:00Z],
               ~U[2026-11-29 10:05:00Z]
             ]
    end
  end

  describe "reads" do
    setup do
      browser =
        "blog.example|198.51.100.4|NZ|https://news.ycombinator.com/item|Mozilla/5.0 Safari/605"

      lines =
        for i <- 1..3,
            do:
              entry(
                "2026-11-29T10:06:0#{i}Z",
                msg("162.158.1.#{i}", "be_blog", 200, "/post/#{i}", browser)
              )

      bot =
        entry(
          "2026-11-29T10:06:09Z",
          msg("66.249.66.1", "be_blog", 200, "/robots.txt", "blog.example||US||Googlebot/2.1")
        )

      {:ok, _} =
        Traffic.rollup_bucket(@bucket,
          hosts: ["server4"],
          query_fun: stub(%{"server4" => {:ok, [bot | lines]}})
        )

      :ok
    end

    test "fleet_overview: per-project 5-minute human series over 24 h with headline numbers" do
      overview = Traffic.fleet_overview(~U[2026-11-29 10:12:00Z])

      assert length(overview.buckets) == 288
      assert [%{slug: "blog"} = blog] = overview.projects
      assert Enum.sum(blog.series) == 3
      assert blog.last_hour == 3
      assert blog.error_share == 0.0
      assert overview.collected == 1
    end

    test "project_report: series, summary and the public-project tops" do
      report =
        Traffic.project_report(
          %{slug: "blog", audience: :public},
          "24h",
          ~U[2026-11-29 10:12:00Z]
        )

      assert report.grain == :five_min
      assert report.summary.human == 3
      assert report.summary.bot == 1
      assert report.summary.peak_uniques == 1
      assert [%{key: "/post/:id", requests: 3}] = report.routes
      assert [%{key: "news.ycombinator.com", requests: 3}] = report.referrers
      assert [%{key: "NZ", requests: 3}] = report.countries
      assert Enum.any?(report.series, &(&1.human == 3 and &1.bot == 1))
    end

    test "an unknown range falls back to 24h" do
      assert %{range: "24h"} =
               Traffic.project_report(%{slug: "blog"}, "bogus", ~U[2026-11-29 10:12:00Z])
    end
  end

  test "run_maintenance is idempotent and reports, never raises" do
    now = ~U[2026-11-29 11:07:00Z]
    first = Traffic.run_maintenance(now)
    second = Traffic.run_maintenance(now)

    assert first.partition_errors == []
    assert second.partition_errors == []
    assert Enum.all?(second.folds, fn {_, _, result} -> result == :ok end)
  end

  test "the rollup job is leader-gated and safe to run" do
    assert :ok = perform_job(OpsCenter.Jobs.TrafficRollup, %{})
  end

  defp perform_job(worker, args), do: worker.perform(%Oban.Job{args: args})
end

defmodule OpsCenter.AppMetricsTest do
  @moduledoc "B-3252: per-minute replace, latest-per-replica, partitions + retention."

  use OpsCenter.DataCase, async: false

  alias OpsCenter.AppMetrics
  alias OpsCenter.Repo

  defp payload(metrics), do: OpsCenter.Runtime.Metrics.build_payload(metrics, ~U[2026-11-29 13:00:00Z])

  test "a second push in the same minute replaces, never adds" do
    id = {"am-a", "server4", ""}
    at = ~U[2026-11-29 13:00:10Z]

    {:ok, 1} =
      AppMetrics.record(id, payload([%{name: "users_total", kind: :gauge, value: 10}]), at)

    {:ok, 1} =
      AppMetrics.record(
        id,
        payload([%{name: "users_total", kind: :gauge, value: 12}]),
        DateTime.shift(at, second: 30)
      )

    assert [%{value: 12.0}] = AppMetrics.latest("am-a", now: DateTime.shift(at, minute: 1))
  end

  test "latest is one row per series per replica, newest minute wins" do
    now = ~U[2026-11-29 13:05:00Z]

    for {server, value, at} <- [
          {"server4", 1, ~U[2026-11-29 13:00:00Z]},
          {"server4", 2, ~U[2026-11-29 13:03:00Z]},
          {"server5", 7, ~U[2026-11-29 13:04:00Z]}
        ] do
      {:ok, _} =
        AppMetrics.record(
          {"am-b", server, ""},
          payload([%{name: "beam_process_count", kind: :gauge, value: value}]),
          at
        )
    end

    rows = AppMetrics.latest("am-b", now: now)

    assert rows |> Enum.map(&{&1.server, &1.value}) |> Enum.sort() == [
             {"server4", 2.0},
             {"server5", 7.0}
           ]
  end

  test "labels are an order-independent series key" do
    assert AppMetrics.labels_key(%{"b" => "2", "a" => "1"}) == "a=1,b=2"
    assert AppMetrics.labels_key(%{}) == ""
  end

  test "series/6 averages across replicas per step" do
    at = ~U[2026-11-29 13:00:00Z]

    for {server, v} <- [{"server4", 10}, {"server5", 20}] do
      {:ok, _} =
        AppMetrics.record(
          {"am-c", server, ""},
          payload([%{name: "users_total", kind: :gauge, value: v}]),
          at
        )
    end

    assert [%{value: avg}] =
             AppMetrics.series("am-c", "users_total", "", at, DateTime.shift(at, minute: 5))

    assert avg == 15.0
  end

  test "maintain/1 creates partitions ahead and drops only expired ones" do
    now = ~U[2026-11-29 10:00:00Z]

    {:ok, _} =
      AppMetrics.record(
        {"am-d", "server4", ""},
        payload([%{name: "users_total", kind: :gauge, value: 1}]),
        ~U[2026-10-01 00:00:00Z]
      )

    dropped = AppMetrics.maintain(now)
    assert "app_metrics_p20261001" in dropped

    %{rows: names} =
      Repo.query!(
        "SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid " <>
          "JOIN pg_class p ON p.oid = i.inhparent WHERE p.relname = 'app_metrics'"
      )

    names = List.flatten(names)
    assert "app_metrics_p20261202" in names
    assert "app_metrics_default" in names
    refute "app_metrics_p20261001" in names
  end

  describe "daily history (B-3244)" do
    defp push(slug, server, at, metrics), do: {:ok, _} = AppMetrics.record({slug, server, ""}, payload(metrics), at)

    test "a day folds to each replica's last reading, averaged across replicas" do
      slug = "am-f-#{System.unique_integer([:positive])}"

      push(slug, "server4", ~U[2026-11-28 08:00:00Z], [
        %{name: "users_total", kind: :gauge, value: 5}
      ])

      push(slug, "server4", ~U[2026-11-28 23:59:00Z], [
        %{name: "users_total", kind: :gauge, value: 10}
      ])

      push(slug, "server5", ~U[2026-11-28 23:58:00Z], [
        %{name: "users_total", kind: :gauge, value: 12}
      ])

      # The next day's readings do not leak into this one.
      push(slug, "server4", ~U[2026-11-29 00:00:00Z], [
        %{name: "users_total", kind: :gauge, value: 99}
      ])

      {:ok, _} = AppMetrics.fold_day(~D[2026-11-28])

      assert [%{name: "users_total", day: ~D[2026-11-28], value: 11.0}] =
               AppMetrics.daily(slug, ~D[2026-11-28], ~D[2026-11-28])
    end

    test "replica-scoped series (in-memory page views) are summed across replicas, not averaged" do
      slug = "am-k-#{System.unique_integer([:positive])}"

      for {server, views} <- [{"server4", 30}, {"server5", 12}] do
        push(slug, server, ~U[2026-11-28 23:59:00Z], [
          %{
            name: "page_views",
            kind: :gauge,
            value: views,
            scope: :replica,
            labels: %{route: "/"}
          },
          %{name: "users_total", kind: :gauge, value: 50}
        ])
      end

      {:ok, _} = AppMetrics.fold_day(~D[2026-11-28])
      rows = Map.new(AppMetrics.daily(slug, ~D[2026-11-28], ~D[2026-11-28]), &{&1.name, &1.value})

      assert rows == %{"page_views" => 42.0, "users_total" => 50.0}
    end

    test "BEAM and collector-health series are not kept as history" do
      slug = "am-g-#{System.unique_integer([:positive])}"

      push(slug, "server4", ~U[2026-11-28 12:00:00Z], [
        %{name: "beam_process_count", kind: :gauge, value: 300},
        %{name: "opscenter_collector_errors", kind: :gauge, value: 1, labels: %{collector: "X"}},
        %{name: "signups", kind: :gauge, value: 3, labels: %{window: "day"}}
      ])

      {:ok, _} = AppMetrics.fold_day(~D[2026-11-28])

      assert [%{name: "signups", labels_key: "window=day", labels: %{"window" => "day"}}] =
               AppMetrics.daily(slug, ~D[2026-11-28], ~D[2026-11-28])
    end

    test "re-folding a day replaces it, so today can be folded every hour" do
      slug = "am-h-#{System.unique_integer([:positive])}"

      push(slug, "server4", ~U[2026-11-28 09:00:00Z], [
        %{name: "users_total", kind: :gauge, value: 1}
      ])

      {:ok, _} = AppMetrics.fold_day(~D[2026-11-28])

      push(slug, "server4", ~U[2026-11-28 10:00:00Z], [
        %{name: "users_total", kind: :gauge, value: 4}
      ])

      {:ok, _} = AppMetrics.fold_day(~D[2026-11-28])

      assert [%{value: 4.0}] = AppMetrics.daily(slug, ~D[2026-11-28], ~D[2026-11-28])
    end

    test "maintain/1 folds yesterday and today" do
      slug = "am-i-#{System.unique_integer([:positive])}"

      push(slug, "server4", ~U[2026-11-28 20:00:00Z], [
        %{name: "users_total", kind: :gauge, value: 7}
      ])

      push(slug, "server4", ~U[2026-11-29 09:00:00Z], [
        %{name: "users_total", kind: :gauge, value: 8}
      ])

      AppMetrics.maintain(~U[2026-11-29 10:00:00Z])

      assert [%{day: ~D[2026-11-28], value: 7.0}, %{day: ~D[2026-11-29], value: 8.0}] =
               AppMetrics.daily(slug, ~D[2026-11-01], ~D[2026-11-30])
    end

    test "trends/3 aligns every series to the range's days, nil where it did not report" do
      slug = "am-j-#{System.unique_integer([:positive])}"

      push(slug, "server4", ~U[2026-11-27 12:00:00Z], [
        %{name: "users_total", kind: :gauge, value: 3}
      ])

      push(slug, "server4", ~U[2026-11-29 12:00:00Z], [
        %{name: "users_total", kind: :gauge, value: 6}
      ])

      for d <- [~D[2026-11-27], ~D[2026-11-29]], do: {:ok, _} = AppMetrics.fold_day(d)

      t = AppMetrics.trends(slug, "30d", ~D[2026-11-29])

      assert t.range == "30d"
      assert length(t.days) == 30
      assert List.last(t.days) == ~D[2026-11-29]
      assert [%{name: "users_total", latest: 6.0, values: values}] = t.series
      assert Enum.take(values, -3) == [3.0, nil, 6.0]
      assert values |> Enum.reject(&is_nil/1) |> length() == 2

      assert AppMetrics.trends(slug, "bogus", ~D[2026-11-29]).range == "30d"
    end
  end
end

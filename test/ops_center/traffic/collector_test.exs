defmodule OpsCenter.Traffic.CollectorTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Traffic.Collector

  @from ~U[2026-12-01T10:00:00Z]
  @to ~U[2026-12-01T10:05:00Z]

  defp collect!(query_fun, hosts \\ ["server4"]) do
    Collector.collect(@from, @to, hosts: hosts, query_fun: query_fun)
  end

  test "a healthy host collects a complete window" do
    result =
      collect!(fn _host, _query, _opts -> {:ok, []} end)

    assert result.lines == []
    refute result.partial
    assert result.errors == []
    assert result.truncated == []
  end

  test "a transient VictoriaLogs failure is retried instead of marking the bucket partial" do
    {:ok, pid} = Agent.start_link(fn -> 0 end, name: __MODULE__.FlakyCounter)

    query_fun = fn _host, _query, _opts ->
      Agent.update(pid, &(&1 + 1))

      # B-3314: the observed prod failure is an idle keep-alive connection
      # coming back ":closed" once, then working.
      if Agent.get(pid, & &1) == 1 do
        raise Req.TransportError, reason: :closed
      else
        {:ok, []}
      end
    end

    result = collect!(query_fun)

    refute result.partial, "the retry should have recovered the window"
    assert result.errors == []
    assert Agent.get(pid, & &1) == 2
  end

  test "a host that keeps failing still marks the bucket partial exactly once-retried" do
    {:ok, pid} = Agent.start_link(fn -> 0 end, name: __MODULE__.DeadCounter)

    query_fun = fn _host, _query, _opts ->
      Agent.update(pid, &(&1 + 1))
      raise Req.TransportError, reason: :econnrefused
    end

    result = collect!(query_fun, ["server4", "server5"])

    assert result.partial
    assert [{host, _reason} | _] = result.errors
    assert host == "server4"
    # one retry per host, no more
    assert Agent.get(pid, & &1) == 4
  end
end

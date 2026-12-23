defmodule OpsCenter.ReadRepoReadsTest do
  @moduledoc """
  B-5196 step 2: which reads go through `OpsCenter.ReadRepo` (the read replica
  when it runs). Source checks, so a later edit does not silently move a read
  back to the leader, or a read-your-writes path onto the replica.
  """
  use ExUnit.Case, async: true

  @lib Path.expand("../../lib/ops_center", __DIR__)

  defp src(path), do: File.read!(Path.join(@lib, path))

  # The body of `def name(` up to the next top-level def.
  defp fun_body(source, name) do
    [_, rest] = String.split(source, ~r/\n  def #{name}\(/, parts: 2)
    [body | _] = String.split(rest, ~r/\n  (def|defp|@doc|@spec) /, parts: 2)
    body
  end

  @primary_query ~r/(?<!Read)Repo\.query!/

  test "MCP tool usage reads through ReadRepo" do
    s = src("domain/mcp_tool_call.ex")
    assert s =~ "ReadRepo.query!"
    refute s =~ @primary_query
  end

  test "the insight replay reads through ReadRepo" do
    s = src("insight/replay.ex")
    assert s =~ "ReadRepo.query!"
    refute s =~ @primary_query
  end

  test "the metrics panel reads through ReadRepo; writes and maintenance stay on Repo" do
    s = src("app_metrics.ex")

    for f <- ~w(latest series daily) do
      body = fun_body(s, f)
      assert body =~ "ReadRepo.query!", "AppMetrics.#{f} does not read through ReadRepo"
      refute body =~ @primary_query, "AppMetrics.#{f} still reads from Repo"
    end

    for f <- ~w(record fold_day maintain) do
      refute fun_body(s, f) =~ "ReadRepo", "AppMetrics.#{f} must stay on Repo"
    end
  end

  test "traffic page reads split: history through ReadRepo, writes and maintenance on Repo" do
    s = src("traffic/store.ex")
    # One place decides history vs fresh (Store.fresh_cutoff/2): read/3.
    assert fun_body(s, "fresh_cutoff") =~ "Map.fetch!(@fresh_s, grain)"
    assert s =~ "if side == :history, do: OpsCenter.ReadRepo, else: Repo"

    for f <-
          ~w(replace_bucket fold_hour fold_day ensure_partitions ensure_day_partition drop_expired) do
      refute fun_body(s, f) =~ "ReadRepo", "Traffic.Store.#{f} must stay on Repo"
    end
  end
end

defmodule OpsCenter.VictoriaLogs.ClientCollectTest do
  @moduledoc """
  B-84: `query_cluster/2` must report a peer that did not answer in time.
  A silently dropped peer made an incomplete result look complete, so no
  caller could treat "no lines" as "nothing is failing".
  """
  use ExUnit.Case, async: true

  alias OpsCenter.VictoriaLogs.Client

  test "entries are merged and a clean run has no errors" do
    yields = [
      {"host-a", {:ok, {:ok, [%{"_msg" => "a"}]}}},
      {"host-b", {:ok, {:ok, [%{"_msg" => "b"}]}}}
    ]

    assert {[%{"_msg" => "a"}, %{"_msg" => "b"}], []} = Client.collect_results(yields)
  end

  test "a peer that returned an error is reported" do
    assert {[], [{"host-a", :econnrefused}]} =
             Client.collect_results([{"host-a", {:ok, {:error, :econnrefused}}}])
  end

  test "a peer that did not answer in time is reported, not dropped" do
    yields = [{"host-a", {:ok, {:ok, [%{"_msg" => "a"}]}}}, {"host-b", nil}]

    assert {[%{"_msg" => "a"}], [{"host-b", :timeout}]} = Client.collect_results(yields)
  end

  test "a peer task that exited is reported" do
    assert {[], [{"host-a", {:exit, :killed}}]} =
             Client.collect_results([{"host-a", {:exit, :killed}}])
  end
end

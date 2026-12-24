defmodule OpsCenter.Infrastructure.MariaDBRefreshTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Infrastructure.MariaDBRefresh

  @ok %{io_running: "Yes", sql_running: "Yes", seconds_behind: 0}

  describe "pick_source/3" do
    test "a caught-up replica that serves live wins over one that doesn't (a db voter)" do
      statuses = %{"voter" => {:ok, @ok}, "beta" => {:ok, @ok}}
      assert MariaDBRefresh.pick_source("alpha", statuses, ["alpha", "beta"]) == "beta"
    end

    test "a voter is used only when no server of live's is a caught-up replica" do
      statuses = %{"voter" => {:ok, @ok}, "beta" => {:ok, %{@ok | seconds_behind: 300}}}
      assert MariaDBRefresh.pick_source("alpha", statuses, ["alpha", "beta"]) == "voter"
    end

    test "lagging, stopped, unknown or unreachable replicas fall back to the home host" do
      statuses = %{
        "a" => {:ok, %{@ok | seconds_behind: nil}},
        "b" => {:ok, %{@ok | sql_running: "No"}},
        "c" => {:ok, nil},
        "d" => {:error, :econnrefused}
      }

      assert MariaDBRefresh.pick_source("alpha", statuses, []) == "alpha"
    end

    test "the home host is never picked as a replica" do
      assert MariaDBRefresh.pick_source("alpha", %{"alpha" => {:ok, @ok}}, ["alpha"]) == "alpha"
    end
  end
end

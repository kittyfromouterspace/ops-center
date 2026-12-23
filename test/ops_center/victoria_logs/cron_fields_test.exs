defmodule OpsCenter.VictoriaLogs.CronFieldsTest do
  @moduledoc "B-21: a cron run's log line is queryable by project and cron in VictoriaLogs."
  use ExUnit.Case, async: true

  alias OpsCenter.VictoriaLogs.Logger, as: VLLogger

  test "project, cron and cron_status metadata become fields; component stays the partition" do
    entry =
      VLLogger.build_entry(%{
        level: :info,
        msg: {:string, "cron nightly succeeded"},
        meta: %{
          time: System.os_time(:microsecond),
          component: "cron",
          project: "shop",
          cron: "nightly",
          cron_status: :succeeded
        }
      })

    assert entry["component"] == "cron"
    assert entry["project"] == "shop"
    assert entry["cron"] == "nightly"
    assert entry["cron_status"] == "succeeded"
  end

  test "lines without them carry no such fields" do
    entry =
      VLLogger.build_entry(%{
        level: :info,
        msg: {:string, "x"},
        meta: %{time: System.os_time(:microsecond)}
      })

    refute Map.has_key?(entry, "project")
    refute Map.has_key?(entry, "cron")
  end
end

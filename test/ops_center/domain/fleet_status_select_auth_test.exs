defmodule OpsCenter.Domain.FleetStatusSelectAuthTest do
  @moduledoc """
  B-5113: a log read refused because ops center has no (or a wrong) select
  password must say so, not blame the LogsQL.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Domain.FleetStatus

  @select_disabled "requests to /select/* are disabled with -select.disable command-line flag"

  test "a 400 naming select.disable reports the missing select password" do
    note =
      FleetStatus.partial_coverage_note([
        {:"ops_center_x@10.0.0.1", {:http, 400, @select_disabled}}
      ])

    assert note =~ "VICTORIALOGS_SELECT_PASSWORD"
    assert note =~ "insert-only"
    refute note =~ "LogsQL is invalid"
  end

  test "a 401 from the store reports a wrong select password" do
    note =
      FleetStatus.partial_coverage_note([
        {:"ops_center_x@10.0.0.1", {:http, 401, "Unauthorized"}}
      ])

    assert note =~ "VICTORIALOGS_SELECT_PASSWORD"
    assert note =~ "rejected"
    refute note =~ "LogsQL is invalid"
  end

  test "a real LogsQL error keeps the query wording" do
    note =
      FleetStatus.partial_coverage_note([
        {:"ops_center_x@10.0.0.1", {:http, 400, "cannot parse query"}}
      ])

    assert note =~ "LogsQL is invalid"
  end
end

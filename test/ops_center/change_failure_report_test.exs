defmodule OpsCenter.ChangeFailureReportTest do
  @moduledoc "B-2016: report/1's SQL runs against the real schema (the logic is covered in ChangeFailureTest)."
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ChangeFailure

  test "report/1 queries swaps, artifacts and incidents and returns the envelope" do
    # Act
    assert {:ok, report} = ChangeFailure.report(days: 7, window_hours: 12)
    assert {:ok, filtered} = ChangeFailure.report(project: "nope")

    # Assert
    assert %{"days" => 7, "window_hours" => 12, "projects" => []} = report
    assert filtered["projects"] == []
  end
end

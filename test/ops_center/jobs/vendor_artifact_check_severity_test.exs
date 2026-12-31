defmodule OpsCenter.Jobs.VendorArtifactCheckSeverityTest do
  @moduledoc """
  B-101: an advisory finding was always `:info`, so "19 advisories (worst:
  critical)" on the toolchain that builds every release ranked below every
  warning. The advisories that reach a finding affect the pin (or have a range
  nobody could parse), so the finding carries their rating, like the
  dependency and host-package checks do.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.VendorArtifactCheck

  @artifact %{name: "example-tool", declared_version: "1.2.3", in_execution_path?: true}

  defp advisory(severity, ranges \\ ["< 2.0.0"]),
    do: %{ghsa_id: "GHSA-test", severity: severity, vulnerable_ranges: ranges}

  test "a critical advisory that affects the pin is critical" do
    assert VendorArtifactCheck.advisory_severity(@artifact, [
             advisory("low"),
             advisory("critical")
           ]) == :critical
  end

  test "high, medium and unrated advisories are warnings" do
    for rating <- ["high", "medium", nil] do
      assert VendorArtifactCheck.advisory_severity(@artifact, [advisory(rating)]) == :warning
    end
  end

  test "only low advisories stay info" do
    assert VendorArtifactCheck.advisory_severity(@artifact, [advisory("low")]) == :info
  end

  test "an artifact outside the execution path stays info, whatever the rating" do
    artifact = %{@artifact | in_execution_path?: false}
    assert VendorArtifactCheck.advisory_severity(artifact, [advisory("critical")]) == :info
  end

  test "a range nobody could parse is undecided: at least a warning, never critical on its own" do
    unparseable = advisory("critical", ["some free text"])

    assert VendorArtifactCheck.advisory_severity(@artifact, [unparseable]) == :warning

    assert VendorArtifactCheck.advisory_severity(@artifact, [unparseable, advisory("low")]) ==
             :warning

    assert VendorArtifactCheck.advisory_severity(@artifact, [unparseable, advisory("critical")]) ==
             :critical
  end
end

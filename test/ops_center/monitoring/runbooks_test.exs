defmodule OpsCenter.Monitoring.RunbooksTest do
  @moduledoc """
  B-2214: a release has no infrastructure/runbooks directory, so the boot check
  logged CRITICAL "missing runbooks" for every rule on every ops_center boot.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Runbooks

  @baked ["infrastructure/runbooks/disk-high.md", "docs/playbook/05-monitoring.md"]

  test "with no runbook directory on disk (a release), the compile-time set decides" do
    gone = Path.join(System.tmp_dir!(), "no-such-runbooks-#{System.unique_integer([:positive])}")

    assert Runbooks.exists?("disk-high.md", gone, @baked)
    refute Runbooks.exists?("never-written.md", gone, @baked)
    # Only runbooks count, not any baked document with the same name.
    refute Runbooks.exists?("05-monitoring.md", gone, @baked)
  end

  test "a directory on disk is checked directly, whatever was baked" do
    dir = Path.join(System.tmp_dir!(), "runbooks-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "present.md"), "# x")

    assert Runbooks.exists?("present.md", dir, [])
    refute Runbooks.exists?("disk-high.md", dir, @baked)
  after
    :ok
  end

  test "a rule with no runbook path is missing" do
    refute Runbooks.exists?(nil, "anywhere", @baked)
  end

  test "the real compile-time set carries this repo's runbooks" do
    gone = Path.join(System.tmp_dir!(), "no-such-runbooks-#{System.unique_integer([:positive])}")
    assert Runbooks.exists?("disk-high.md", gone)
  end
end

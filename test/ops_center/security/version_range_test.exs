defmodule OpsCenter.Security.VersionRangeTest do
  @moduledoc """
  B-3232: only advisories whose affected ranges include the declared pin are
  actionable. An unparseable range stays visible instead of being cleared.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Security.VersionRange

  test "an unbounded lower bound includes a higher pin" do
    assert VersionRange.check("28.5.0.8", [">= 22.2"]) == :in
  end

  test "an upper bound excludes a newer pin" do
    assert VersionRange.check("1.16.1", [">= 1.13.0, <= 1.14.3"]) == :out
  end

  test "a lower bound excludes an older pin" do
    assert VersionRange.check("1.8.0", [">= 1.13.0"]) == :out
  end

  test "a four-component OTP pin compares numerically" do
    assert VersionRange.check("28.5.0.8", [">= 28.5.0.7, < 28.6"]) == :in
  end

  test "an unknown range form fails closed" do
    assert VersionRange.check("28.5.0.8", ["all versions before 2026"]) == :unparseable
  end
end

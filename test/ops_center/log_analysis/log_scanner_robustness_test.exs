defmodule OpsCenter.LogAnalysis.LogScannerRobustnessTest do
  @moduledoc """
  2026-09-30: after B-1647, two more ways the log rules crashed every scan —
  invalid UTF-8 / NUL in log evidence (Postgres 22021 on the finding write)
  and ErrorRateSpike's `length(0)` on a service with no baseline errors.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.LogAnalysis.Rules.ErrorRateSpike
  alias OpsCenter.LogAnalysis.Scanner

  describe "Scanner.sanitize/1" do
    test "invalid UTF-8 becomes U+FFFD and NUL is dropped, deep through maps and lists" do
      dirty = %{
        "entries" => [%{"_msg" => "bad " <> <<0xB1>> <> " and " <> <<0xE4, 0x05, 0x72>>}],
        "nul" => "a" <> <<0>> <> "b",
        <<0xB1>> => "key"
      }

      clean = Scanner.sanitize(dirty)

      [%{"_msg" => msg}] = clean["entries"]
      assert String.valid?(msg)
      assert msg =~ "\uFFFD"
      assert clean["nul"] == "ab"
      assert Map.has_key?(clean, "\uFFFD")
      assert Scanner.sanitize(:warning) == :warning
      assert Scanner.sanitize(%DateTime{} = ~U[2026-09-30 08:00:00Z]) == ~U[2026-09-30 08:00:00Z]
    end
  end

  describe "ErrorRateSpike" do
    test "a spike from a service with NO baseline errors is detected, not a crash" do
      now = DateTime.to_iso8601(DateTime.utc_now())

      entries =
        for i <- 1..60,
            do: %{
              "_time" => now,
              "service" => "quiet_svc",
              "_msg" => "boom #{i}",
              "level" => "error"
            }

      findings = ErrorRateSpike.detect(entries)
      assert [%{scope_key: "quiet_svc"}] = findings
    end

    test "rates are per minute, and an event shipped under two tags counts once (B-2181)" do
      now = DateTime.to_iso8601(DateTime.utc_now())

      # 30 events in the 5-minute window, each shipped twice (node tag + bare IP)
      entries =
        for i <- 1..30,
            _copy <- 1..2,
            do: %{"_time" => now, "service" => "svc", "_msg" => "boom #{i}", "level" => "error"}

      assert [finding] = ErrorRateSpike.detect(entries)
      assert finding.metadata["count"] == 30
      assert finding.metadata["current_rate"] == 6.0
      assert finding.message =~ "svc error rate spiked to 6.0/min"
      assert finding.severity == :warning
    end
  end
end

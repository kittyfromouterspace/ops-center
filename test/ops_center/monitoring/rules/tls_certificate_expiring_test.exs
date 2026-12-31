defmodule OpsCenter.Monitoring.Rules.TlsCertificateExpiringTest do
  @moduledoc """
  B-828 — certificate expiry, which had zero coverage across 57 rules.

  The interesting cases are the three-state distinction: expiring, unknown, and
  fine-despite-a-failed-check. Collapsing "cannot read" into either of the others
  would recreate the blindness this closes.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.TlsCertificateExpiring
  alias OpsCenter.Monitoring.TlsProbe

  @now ~U[2026-07-30 12:00:00Z]

  defp row(attrs) do
    Map.merge(
      %{
        domain: "shop.example.org",
        not_after: nil,
        issuer: "YE2",
        project_slug: "ops_center",
        checked_at: @now,
        error: nil
      },
      Map.new(attrs)
    )
  end

  defp in_days(d), do: DateTime.shift(@now, second: trunc(d * 86_400))

  describe "expiry thresholds" do
    test "a comfortably valid certificate is silent" do
      assert TlsCertificateExpiring.findings_for([row(not_after: in_days(60))], @now) == []
    end

    test "the live fleet on 2026-07-30 is silent" do
      # Measured for real: ops-center.example.org 2026-09-02, chat.example.org 2026-10-07.
      rows = [
        row(domain: "ops-center.example.org", not_after: ~U[2026-09-02 10:55:23Z]),
        row(domain: "chat.example.org", not_after: ~U[2026-10-07 10:18:00Z])
      ]

      assert TlsCertificateExpiring.findings_for(rows, @now) == []
    end

    test "warns inside 21 days" do
      [f] = TlsCertificateExpiring.findings_for([row(not_after: in_days(20))], @now)
      assert f.severity == :warning
      assert f.message =~ "expires in 20.0 days"
      # 21 is deliberately AFTER certbot's 30-day renewal point, so the alert
      # means renewal already failed rather than "renewal is due".
      assert f.message =~ "renewal has already failed"
    end

    test "criticals inside 7 days" do
      [f] = TlsCertificateExpiring.findings_for([row(not_after: in_days(3))], @now)
      assert f.severity == :critical
    end

    test "an ALREADY EXPIRED certificate says so plainly" do
      [f] = TlsCertificateExpiring.findings_for([row(not_after: in_days(-3))], @now)
      assert f.severity == :critical
      assert f.message =~ "EXPIRED 3.0 days ago"
      assert f.message =~ "clients are failing now"
    end

    test "the boundary is inclusive — exactly 21 days warns" do
      [f] = TlsCertificateExpiring.findings_for([row(not_after: in_days(21))], @now)
      assert f.severity == :warning
    end
  end

  describe "unreadable is its own state" do
    test "a known-distant expiry stays silent even if the last check errored" do
      # We still know when it expires. A blip while holding 60 days of validity
      # is genuinely not worth waking anyone.
      r = row(not_after: in_days(60), error: "{:connect, :timeout}")
      assert TlsCertificateExpiring.findings_for([r], @now) == []
    end

    test "never-read and stale warns, and says expiry is UNKNOWN" do
      r =
        row(
          not_after: nil,
          error: "{:connect, :nxdomain}",
          checked_at: DateTime.shift(@now, day: -2)
        )

      [f] = TlsCertificateExpiring.findings_for([r], @now)
      assert f.severity == :warning
      assert f.message =~ "UNKNOWN"
      assert f.message =~ "not evidence the certificate is healthy"
    end

    test "never-read but only just failed is SILENT — one blip is not an incident" do
      # The check runs every 6h; @stale_hours is 26, so this needs several
      # consecutive failures before it speaks.
      r = row(not_after: nil, error: "boom", checked_at: DateTime.shift(@now, hour: -2))
      assert TlsCertificateExpiring.findings_for([r], @now) == []
    end

    test "a freshly added domain with no attempt yet is silent" do
      assert TlsCertificateExpiring.findings_for([row(not_after: nil, checked_at: nil)], @now) ==
               []
    end
  end

  describe "TlsProbe.parse_time/1 — the two-digit year trap" do
    test "utcTime 00-49 is 20xx" do
      assert {:ok, dt} = TlsProbe.parse_time({:utcTime, ~c"300901120000Z"})
      assert dt.year == 2030
    end

    test "utcTime 50-99 is 19xx" do
      # Getting this backwards turns a cert valid to 2030 into one that expired
      # in 1930 — an instant false critical that looks like a real emergency.
      assert {:ok, dt} = TlsProbe.parse_time({:utcTime, ~c"960901120000Z"})
      assert dt.year == 1996
    end

    test "the 49/50 boundary" do
      assert {:ok, %{year: 2049}} = TlsProbe.parse_time({:utcTime, ~c"490101000000Z"})
      assert {:ok, %{year: 1950}} = TlsProbe.parse_time({:utcTime, ~c"500101000000Z"})
    end

    test "generalTime is unambiguous" do
      assert {:ok, dt} = TlsProbe.parse_time({:generalTime, ~c"20500901120000Z"})
      assert dt.year == 2050
    end

    test "garbage yields :error rather than a wrong date" do
      assert TlsProbe.parse_time({:utcTime, ~c"nonsense"}) == :error
      assert TlsProbe.parse_time({:utcTime, ~c"301301120000Z"}) == :error
      assert TlsProbe.parse_time(:something_else) == :error
    end
  end

  describe "reserved names" do
    test "RFC 2606 / 6761 domains are never judged (gone.test, 2026-10-12)" do
      rows =
        for d <- ~w(gone.test www.shared.test a.example x.invalid localhost),
            do: row(domain: d, checked_at: DateTime.shift(@now, day: -2))

      assert TlsCertificateExpiring.findings_for(rows, @now) == []
    end

    test "B-100: the same never-public names certificate issuing refuses" do
      rows =
        for d <- ~w(ops-center.internal box.lan app.local),
            do: row(domain: d, checked_at: DateTime.shift(@now, day: -2))

      assert TlsCertificateExpiring.findings_for(rows, @now) == []
    end

    test "a real domain that has never been read still warns" do
      [_] =
        TlsCertificateExpiring.findings_for(
          [row(domain: "fertil.pt", checked_at: DateTime.shift(@now, day: -2))],
          @now
        )
    end
  end
end

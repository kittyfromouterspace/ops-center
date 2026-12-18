defmodule OpsCenter.Monitoring.Rules.BackupArchiveStaleTest do
  @moduledoc """
  B-840 — the OFFSITE end of the nightly backup.

  The load-bearing property is the three-state distinction. B-821's own incident
  is the argument: the job reported success for two weeks while omitting the two
  largest databases, so "we could not tell" collapsing into "fine" is exactly the
  failure this rule exists to not repeat.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.BackupArchiveStale

  @now ~U[2026-07-30 19:00:00Z]

  defp fact(attrs) do
    Map.merge(
      %{
        server_name: "server3",
        collected_at: @now,
        archives: %{"count" => 19},
        newest_archive_name: "db-all-full-20260730T020406Z",
        newest_archive_at: DateTime.shift(@now, hour: -6),
        archives_error: nil
      },
      Map.new(attrs)
    )
  end

  defp run(f), do: BackupArchiveStale.findings_for("server3", f, @now)

  describe "fresh" do
    test "a recent archive is silent" do
      assert run(fact([])) == []
    end

    test "35h is inside the window — one missed run plus slack must not alert" do
      assert run(fact(newest_archive_at: DateTime.shift(@now, hour: -35))) == []
    end

    test "a failed scan is a BLIP while the known answer is still fresh" do
      # Deliberate asymmetry, same as TlsCertificateExpiring: one unreadable
      # listing while holding a 6h-old archive is not worth an alert.
      assert run(fact(archives_error: "tarsnap: Cannot read key file")) == []
    end
  end

  describe "stale — a real answer that is too old" do
    test "past 36h it is critical and names the age" do
      [f] = run(fact(newest_archive_at: DateTime.shift(@now, hour: -50)))

      assert f.severity == :critical
      assert f.message =~ "50.0h old"
      assert f.metadata["host"] == "server3"
    end

    test "a readable but EMPTY archive set is the worst case, not the quietest" do
      # A successful scan that found nothing must not hide behind `unknown`.
      [f] =
        run(fact(archives: %{"count" => 0}, newest_archive_at: nil, newest_archive_name: nil))

      assert f.severity == :critical
      assert f.message =~ "NO offsite archives at all"
    end

    test "stale AND unreadable says both — the age is a floor, not the truth" do
      [f] =
        run(
          fact(
            newest_archive_at: DateTime.shift(@now, hour: -50),
            archives_error: "tarsnap: Cannot read key file: /etc/tarsnap/tarsnap.key"
          )
        )

      assert f.severity == :critical
      assert f.message =~ "cannot be read"
      assert f.message =~ "may be older still"
    end
  end

  describe "unknown — we could not ask" do
    test "a declared host that has never reported facts" do
      [f] = BackupArchiveStale.findings_for("server3", nil, @now)

      assert f.severity == :warning
      assert f.message =~ "UNKNOWN"
      assert f.metadata["state"] == "unknown"
    end

    test "no readable timestamp is unknown, not fine" do
      [f] = run(fact(newest_archive_at: nil, archives: %{"count" => nil}))

      assert f.severity == :warning
      assert f.message =~ "UNKNOWN"
    end

    test "a scan failing for over 6h stops being a blip" do
      [f] =
        run(
          fact(
            archives_error: "tarsnap: Cannot read key file",
            collected_at: DateTime.shift(@now, hour: -8)
          )
        )

      assert f.severity == :warning
      assert f.message =~ "unreadable for 8.0h"
      # It must still say what the last known archive was — losing that would
      # make the alert less useful than the raw JSON on the host.
      assert f.message =~ "6.0h old"
    end

    test "a runaway error string is truncated rather than shipped whole" do
      [f] = run(fact(newest_archive_at: nil, archives_error: String.duplicate("x", 500)))

      assert String.length(f.message) < 400
    end
  end

  describe "the finding" do
    test "carries the archive name so the operator need not go look it up" do
      [f] = run(fact(newest_archive_at: DateTime.shift(@now, hour: -50)))

      assert f.metadata["newest_archive_name"] == "db-all-full-20260730T020406Z"
      assert f.metadata["max_age_seconds"] == 36 * 3600
    end

    test "scopes per host so two backup hosts do not collapse into one alert" do
      a = BackupArchiveStale.findings_for("server3", nil, @now)
      b = BackupArchiveStale.findings_for("server9", nil, @now)

      assert hd(a).scope_key != hd(b).scope_key
    end
  end
end

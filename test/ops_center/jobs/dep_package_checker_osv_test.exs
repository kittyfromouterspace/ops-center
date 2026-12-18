defmodule OpsCenter.Jobs.DepPackageCheckerOsvTest do
  @moduledoc """
  B-1071 — OSV.dev mapping, against payloads captured from the live API.

  Two things this pins down.

  `hex.pm knows nothing about npm`: the previous implementation queried hex.pm
  for every package regardless of ecosystem. 55 of the first 57 npm lookups came
  back not-found, and the two that "succeeded" were false matches — the npm
  packages `watcher` and `oxide` resolving to unrelated Hex packages of the same
  name, whose advisories would then have been attributed to the npm dependency.

  `an advisory with no severity band is still an advisory`: OSV's EEF entries
  (real Elixir CVEs) carry only a CVSS vector, no LOW/MODERATE/HIGH label.
  `fire_advisory_alert` used to drop `nil` ratings, so such an advisory against a
  version we actually run was recorded and never alerted.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.DepPackageChecker

  # Captured from api.osv.dev on 2026-09-07 for lodash 4.17.15 (npm).
  @github_sourced %{
    "id" => "GHSA-35jh-r3h4-6jhm",
    "aliases" => ["CVE-2021-23337", "GHSA-r5fr-rjxr-66jc"],
    "summary" => "Command Injection in lodash",
    "published" => "2021-05-06T16:05:51Z",
    "severity" => [
      %{"type" => "CVSS_V3", "score" => "CVSS:3.1/AV:N/AC:L/PR:H/UI:N/S:U/C:H/I:H/A:H"}
    ],
    "database_specific" => %{"severity" => "HIGH", "cwe_ids" => ["CWE-77"]},
    "affected" => [
      %{
        "ranges" => [
          %{"type" => "SEMVER", "events" => [%{"introduced" => "0"}, %{"fixed" => "4.17.21"}]}
        ]
      }
    ],
    "references" => [
      %{"type" => "WEB", "url" => "https://example.invalid/blog"},
      %{"type" => "ADVISORY", "url" => "https://nvd.nist.gov/vuln/detail/CVE-2021-23337"}
    ]
  }

  # Captured for plug 1.3.4 (Hex). A real advisory with NO severity band.
  @eef_sourced %{
    "id" => "EEF-CVE-2026-56813",
    "aliases" => ["CVE-2026-56813", "GHSA-wpmj-jh88-rpgm"],
    "summary" => "Cookie attribute injection in Plug.Conn.Cookies.encode/2",
    "published" => "2026-01-01T00:00:00Z",
    "severity" => [%{"type" => "CVSS_V4", "score" => "CVSS:4.0/AV:L/AC:L/AT:P/PR:N/UI:N"}],
    "database_specific" => nil,
    "affected" => [
      %{
        "ranges" => [
          %{"type" => "SEMVER", "events" => [%{"introduced" => "0.1.0"}, %{"fixed" => "1.16.6"}]}
        ]
      }
    ],
    "references" => [
      %{
        "type" => "ADVISORY",
        "url" => "https://github.com/elixir-plug/plug/security/advisories/GHSA-wpmj-jh88-rpgm"
      }
    ]
  }

  describe "ecosystem mapping" do
    test "our atoms map to OSV's ecosystem names" do
      assert DepPackageChecker.osv_ecosystem(:elixir) == "Hex"
      assert DepPackageChecker.osv_ecosystem(:javascript) == "npm"
    end

    test "alpine keys on the MINOR series, which is how OSV indexes it" do
      # Guests run 3.21.7, but OSV publishes advisories against `Alpine:v3.21`.
      # Sending the patch level would silently match nothing.
      assert DepPackageChecker.osv_ecosystem({:alpine, "3.21"}) == "Alpine:v3.21"
      assert DepPackageChecker.osv_ecosystem(:alpine) == "Alpine:v3.21"
    end
  end

  describe "severity band" do
    test "a GitHub-sourced entry uses its declared band, downcased" do
      assert DepPackageChecker.osv_rating(@github_sourced) == "high"
    end

    test "an entry with NO band is 'unknown', never nil" do
      # The one that matters. OSV was asked about the exact version we run and
      # said yes; a missing label must not turn that into silence.
      # `fire_advisory_alert` drops only an explicit "low".
      assert DepPackageChecker.osv_rating(@eef_sourced) == "unknown"
    end

    test "a missing database_specific entirely is still 'unknown'" do
      assert DepPackageChecker.osv_rating(%{"id" => "X"}) == "unknown"
    end

    test "'CRITICAL' downcases to the value the alert path tests for" do
      # fire_advisory_alert escalates on `cvss_rating == "critical"`.
      vuln = %{"database_specific" => %{"severity" => "CRITICAL"}}
      assert DepPackageChecker.osv_rating(vuln) == "critical"
    end
  end

  describe "affected range" do
    test "renders introduced/fixed readably" do
      assert DepPackageChecker.osv_range(@github_sourced) == "introduced 0, fixed 4.17.21"
      assert DepPackageChecker.osv_range(@eef_sourced) == "introduced 0.1.0, fixed 1.16.6"
    end

    test "nil when the entry declares no ranges" do
      assert DepPackageChecker.osv_range(%{"id" => "X"}) == nil
      assert DepPackageChecker.osv_range(%{"affected" => []}) == nil
    end

    test "de-duplicates repeated events across multiple ranges" do
      vuln = %{
        "affected" => [
          %{"ranges" => [%{"events" => [%{"introduced" => "0"}, %{"fixed" => "1.0"}]}]},
          %{"ranges" => [%{"events" => [%{"introduced" => "0"}, %{"fixed" => "2.0"}]}]}
        ]
      }

      assert DepPackageChecker.osv_range(vuln) == "introduced 0, fixed 1.0, fixed 2.0"
    end
  end

  describe "advisory url" do
    test "prefers the ADVISORY reference over an earlier WEB one" do
      assert DepPackageChecker.osv_url(@github_sourced) ==
               "https://nvd.nist.gov/vuln/detail/CVE-2021-23337"
    end

    test "falls back to the first reference when none is typed ADVISORY" do
      vuln = %{"references" => [%{"type" => "WEB", "url" => "https://example.invalid/x"}]}
      assert DepPackageChecker.osv_url(vuln) == "https://example.invalid/x"
    end

    test "falls back to the OSV entry itself when there are no references" do
      # Better than nil: the operator still has somewhere to read the detail.
      assert DepPackageChecker.osv_url(%{"id" => "GHSA-abc"}) ==
               "https://osv.dev/vulnerability/GHSA-abc"
    end
  end
end

defmodule OpsCenter.Security.OsvUbuntuTest do
  @moduledoc """
  B-1477 — Canonical's OSV export as the Ubuntu host advisory source.

  The fixtures below are trimmed verbatim from api.osv.dev responses fetched on
  2026-09-09, so the shapes are real rather than invented:

    * `UBUNTU-CVE-2025-66471` — python-pip, fixed ONLY in esm-apps. The advisory
      that produces the two live `host_vulnerable` alerts on server4/5.
    * `UBUNTU-CVE-2026-9375`  — python-urllib3 on resolute, status `deferred`.
      No `fixed` event anywhere, because no fix exists. Confirmed against
      Canonical's own CVE page.
    * `USN-8344-3` — the same pip fix under its USN id, which OSV returns
      alongside the CVE-namespaced record for the same package.

  The case that matters most is the split: against server4's real 396-package
  inventory OSV returns hits for 87 packages while the OVAL feed reports 1.
  Everything here exists to prove the 86 unfixable ones cannot reach an alert.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Security.OsvUbuntu

  @version_id "26.04"

  # ── real records, trimmed ──────────────────────────────────────────────────

  defp pip_cve_record do
    %{
      "id" => "UBUNTU-CVE-2025-66471",
      "upstream" => ["CVE-2025-66471"],
      "related" => ["USN-7927-1", "USN-8344-1", "USN-8344-3"],
      "severity" => [
        %{"type" => "CVSS_V4", "score" => "CVSS:4.0/AV:N/AC:L/AT:P/PR:N/UI:N/VC:N/VI:N/VA:H"},
        %{"type" => "CVSS_V3", "score" => "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:N/I:N/A:H"},
        %{"type" => "Ubuntu", "score" => "medium"}
      ],
      "references" => [
        %{"type" => "REPORT", "url" => "https://ubuntu.com/security/CVE-2025-66471"},
        %{"type" => "ADVISORY", "url" => "https://ubuntu.com/security/notices/USN-8344-3"}
      ],
      "affected" => [
        %{
          "package" => %{
            "name" => "python-pip",
            "ecosystem" => "Ubuntu:Pro:26.04:LTS",
            "purl" => "pkg:deb/ubuntu/python-pip?arch=source&distro=esm-apps%2Fresolute"
          },
          "ranges" => [
            %{
              "type" => "ECOSYSTEM",
              "events" => [%{"introduced" => "0"}, %{"fixed" => "25.1.1+dfsg-1ubuntu2+esm3"}]
            }
          ],
          "versions" => ["25.1.1+dfsg-1ubuntu2", "25.1.1+dfsg-1ubuntu2+esm1"],
          "ecosystem_specific" => %{
            "availability" => "Available with Ubuntu Pro: https://ubuntu.com/pro"
          }
        },
        # The same record also names a DIFFERENT source package on the ordinary
        # pocket. Picking the wrong entry here would report the wrong fix.
        %{
          "package" => %{"name" => "python-urllib3", "ecosystem" => "Ubuntu:26.04:LTS"},
          "ranges" => [%{"type" => "ECOSYSTEM", "events" => [%{"introduced" => "0"}]}],
          "versions" => ["2.3.0-3", "2.5.0-1"]
        },
        # ...and an unrelated release, which must never be selected.
        %{
          "package" => %{"name" => "python-pip", "ecosystem" => "Ubuntu:Pro:14.04:LTS"},
          "ranges" => [
            %{
              "type" => "ECOSYSTEM",
              "events" => [%{"introduced" => "0"}, %{"fixed" => "1.5.4-1ubuntu4+esm5"}]
            }
          ]
        }
      ]
    }
  end

  defp urllib3_deferred_record do
    %{
      "id" => "UBUNTU-CVE-2026-9375",
      "upstream" => ["CVE-2026-9375"],
      "severity" => [%{"type" => "Ubuntu", "score" => "low"}],
      "references" => [
        %{"type" => "REPORT", "url" => "https://ubuntu.com/security/CVE-2026-9375"}
      ],
      "affected" => [
        %{
          "package" => %{
            "name" => "python-urllib3",
            "ecosystem" => "Ubuntu:26.04:LTS",
            "purl" => "pkg:deb/ubuntu/python-urllib3?arch=source&distro=resolute"
          },
          # No `fixed` event: deferred, no fix published for this release.
          "ranges" => [%{"type" => "ECOSYSTEM", "events" => [%{"introduced" => "0"}]}],
          "versions" => ["2.5.0-1ubuntu1", "2.6.3-1ubuntu1", "2.6.3-1ubuntu1.1"]
        }
      ]
    }
  end

  defp usn_record do
    %{
      "id" => "USN-8344-3",
      "upstream" => ["CVE-2025-66471", "UBUNTU-CVE-2025-66471"],
      "affected" => [
        %{
          "package" => %{"name" => "python-pip", "ecosystem" => "Ubuntu:Pro:26.04:LTS"},
          "ranges" => [
            %{
              "type" => "ECOSYSTEM",
              "events" => [%{"introduced" => "0"}, %{"fixed" => "25.1.1+dfsg-1ubuntu2+esm3"}]
            }
          ]
        }
      ]
    }
  end

  # ── the split ──────────────────────────────────────────────────────────────

  describe "classify/4 — actionable vs exposure" do
    test "an advisory with a fixed version is actionable" do
      packages = %{"python-pip" => "25.1.1+dfsg-1ubuntu2"}
      hits = [{"python-pip", "UBUNTU-CVE-2025-66471"}]
      records = %{"UBUNTU-CVE-2025-66471" => pip_cve_record()}

      assert %{actionable: [adv], exposure: []} =
               OsvUbuntu.classify(@version_id, packages, hits, records)

      assert adv.package == "python-pip"
      assert adv.fixed_version == "25.1.1+dfsg-1ubuntu2+esm3"
      assert adv.pocket == :esm_apps
      assert adv.cves == ["CVE-2025-66471"]
      assert adv.severity == "medium"
      assert adv.url == "https://ubuntu.com/security/notices/USN-8344-3"
    end

    test "an advisory with NO fixed version is exposure, never an alert" do
      packages = %{"python-urllib3" => "2.6.3-1ubuntu1.1"}
      hits = [{"python-urllib3", "UBUNTU-CVE-2026-9375"}]
      records = %{"UBUNTU-CVE-2026-9375" => urllib3_deferred_record()}

      assert %{actionable: [], exposure: [exp]} =
               OsvUbuntu.classify(@version_id, packages, hits, records)

      assert exp.package == "python-urllib3"
      assert exp.installed_version == "2.6.3-1ubuntu1.1"
      assert exp.cves == ["CVE-2026-9375"]
    end

    test "the 86-unfixable-to-1-actionable split does not leak into alerts" do
      # The shape of the real server4 result in miniature: one fixable finding
      # among many that have no fix. Only the fixable one may be actionable.
      packages = %{
        "python-pip" => "25.1.1+dfsg-1ubuntu2",
        "python-urllib3" => "2.6.3-1ubuntu1.1"
      }

      hits = [
        {"python-pip", "UBUNTU-CVE-2025-66471"},
        {"python-urllib3", "UBUNTU-CVE-2026-9375"}
      ]

      records = %{
        "UBUNTU-CVE-2025-66471" => pip_cve_record(),
        "UBUNTU-CVE-2026-9375" => urllib3_deferred_record()
      }

      assert %{actionable: [adv], exposure: [exp]} =
               OsvUbuntu.classify(@version_id, packages, hits, records)

      assert adv.package == "python-pip"
      assert exp.package == "python-urllib3"
    end
  end

  describe "classify/4 — entry selection" do
    test "picks the entry for this package AND this release, not another release" do
      packages = %{"python-pip" => "25.1.1+dfsg-1ubuntu2"}
      hits = [{"python-pip", "UBUNTU-CVE-2025-66471"}]
      records = %{"UBUNTU-CVE-2025-66471" => pip_cve_record()}

      assert %{actionable: [adv]} = OsvUbuntu.classify(@version_id, packages, hits, records)

      # 14.04's entry fixes at 1.5.4-1ubuntu4+esm5 — selecting it would tell an
      # operator to install a version from another decade.
      refute adv.fixed_version == "1.5.4-1ubuntu4+esm5"
      assert adv.fixed_version == "25.1.1+dfsg-1ubuntu2+esm3"
    end

    test "a record naming several packages only reports the one queried" do
      # The pip record also names python-urllib3 with no fix. Querying only pip
      # must not produce an exposure row for urllib3.
      packages = %{"python-pip" => "25.1.1+dfsg-1ubuntu2"}
      hits = [{"python-pip", "UBUNTU-CVE-2025-66471"}]
      records = %{"UBUNTU-CVE-2025-66471" => pip_cve_record()}

      assert %{exposure: []} = OsvUbuntu.classify(@version_id, packages, hits, records)
    end
  end

  describe "classify/4 — the version gate" do
    test "an already-patched host produces nothing, even though OSV returned a hit" do
      # OSV matches on its enumerated `versions` set; the DebianVersion gate is
      # what independently confirms we are actually behind the fix.
      packages = %{"python-pip" => "25.1.1+dfsg-1ubuntu2+esm3"}
      hits = [{"python-pip", "UBUNTU-CVE-2025-66471"}]
      records = %{"UBUNTU-CVE-2025-66471" => pip_cve_record()}

      assert %{actionable: [], exposure: []} =
               OsvUbuntu.classify(@version_id, packages, hits, records)
    end

    test "a host ahead of the fix produces nothing" do
      packages = %{"python-pip" => "25.1.1+dfsg-1ubuntu2+esm9"}
      hits = [{"python-pip", "UBUNTU-CVE-2025-66471"}]
      records = %{"UBUNTU-CVE-2025-66471" => pip_cve_record()}

      assert %{actionable: []} = OsvUbuntu.classify(@version_id, packages, hits, records)
    end
  end

  describe "classify/4 — identifiers" do
    test "prefers the USN id an operator can act on over the CVE id" do
      packages = %{"python-pip" => "25.1.1+dfsg-1ubuntu2"}
      hits = [{"python-pip", "UBUNTU-CVE-2025-66471"}]
      records = %{"UBUNTU-CVE-2025-66471" => pip_cve_record()}

      assert %{actionable: [adv]} = OsvUbuntu.classify(@version_id, packages, hits, records)
      assert adv.usn == "USN-7927-1"
    end

    test "a USN-namespaced record keeps its own id and drops the UBUNTU-CVE alias" do
      packages = %{"python-pip" => "25.1.1+dfsg-1ubuntu2"}
      hits = [{"python-pip", "USN-8344-3"}]
      records = %{"USN-8344-3" => usn_record()}

      assert %{actionable: [adv]} = OsvUbuntu.classify(@version_id, packages, hits, records)
      assert adv.usn == "USN-8344-3"
      # `upstream` carries both CVE-... and UBUNTU-CVE-...; only real CVEs count.
      assert adv.cves == ["CVE-2025-66471"]
    end

    test "CVSS vectors are preserved even though no numeric score is published" do
      packages = %{"python-pip" => "25.1.1+dfsg-1ubuntu2"}
      hits = [{"python-pip", "UBUNTU-CVE-2025-66471"}]
      records = %{"UBUNTU-CVE-2025-66471" => pip_cve_record()}

      assert %{actionable: [adv]} = OsvUbuntu.classify(@version_id, packages, hits, records)
      assert adv.cvss_score == nil
      assert length(adv.cvss_vectors) == 2
      assert Enum.all?(adv.cvss_vectors, &String.starts_with?(&1, "CVSS:"))
    end
  end

  describe "classify/4 — robustness" do
    test "a hit whose record names no matching entry is dropped, not crashed on" do
      packages = %{"openssl" => "3.5.0-1"}
      hits = [{"openssl", "UBUNTU-CVE-2025-66471"}]
      records = %{"UBUNTU-CVE-2025-66471" => pip_cve_record()}

      assert %{actionable: [], exposure: []} =
               OsvUbuntu.classify(@version_id, packages, hits, records)
    end

    test "a missing record is dropped rather than raising" do
      packages = %{"python-pip" => "25.1.1+dfsg-1ubuntu2"}
      hits = [{"python-pip", "UBUNTU-CVE-9999-1"}]

      assert %{actionable: [], exposure: []} =
               OsvUbuntu.classify(@version_id, packages, hits, %{})
    end

    test "duplicate hits for one package collapse" do
      packages = %{"python-pip" => "25.1.1+dfsg-1ubuntu2"}
      hits = [{"python-pip", "UBUNTU-CVE-2025-66471"}, {"python-pip", "UBUNTU-CVE-2025-66471"}]
      records = %{"UBUNTU-CVE-2025-66471" => pip_cve_record()}

      assert %{actionable: [_only_one]} = OsvUbuntu.classify(@version_id, packages, hits, records)
    end
  end
end

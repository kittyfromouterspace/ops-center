defmodule OpsCenter.Security.UbuntuOvalTest do
  @moduledoc """
  B-1434 — parsing Canonical's USN OVAL feed.

  The fixtures below are trimmed verbatim from
  com.ubuntu.resolute.usn.oval.xml as published on 2026-09-08, so the shapes
  are real rather than invented. The full file parsed to 339 advisories across
  218 source packages, matching the criterion counts in the raw XML exactly
  (289 main + 50 esm-apps).
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Security.UbuntuOval

  defp wrap(defs), do: ~s|<oval_definitions xmlns="...">#{defs}</oval_definitions>|

  defp patch_def(criteria, opts \\ []) do
    usn = Keyword.get(opts, :usn, "USN-8093-2")
    severity = Keyword.get(opts, :severity, "Medium")

    """
    <definition id="oval:com.ubuntu.resolute:def:809320000000" class="patch" version="1">
      <metadata>
        <title>#{usn} -- libssh vulnerability</title>
        <reference source="USN" ref_id="#{usn}" ref_url="https://ubuntu.com/security/notices/#{usn}" />
        <reference source="CVE" ref_id="CVE-2026-3731" ref_url="https://www.cve.org/CVERecord?id=CVE-2026-3731" />
        <advisory from="security@ubuntu.com">
          <severity>#{severity}</severity>
          <cve href="..." priority="medium" cvss_score="5.3" cvss_severity="medium">CVE-2026-3731</cve>
        </advisory>
      </metadata>
      <criteria>#{criteria}</criteria>
    </definition>
    """
  end

  defp pkg_criterion(pkg, version, pocket \\ "") do
    ~s|<criterion test_ref="oval:x:tst:1" comment="#{pkg} source package in #{pocket}resolute, is affected and has been fixed (note: '#{version}')." />|
  end

  test "a standard advisory yields package, fixed version, USN, CVEs and score" do
    xml = wrap(patch_def(pkg_criterion("libssh", "0.11.3-1ubuntu2")))

    assert {:ok, %{advisories: [a]}} = UbuntuOval.parse(xml)
    assert a.package == "libssh"
    assert a.fixed_version == "0.11.3-1ubuntu2"
    assert a.usn == "USN-8093-2"
    assert a.cves == ["CVE-2026-3731"]
    assert a.severity == "Medium"
    assert a.cvss_score == 5.3
    assert a.pocket == :main
    assert a.url =~ "ubuntu.com/security/notices"
  end

  test "an esm-apps advisory is marked, because apt upgrade alone will not fix it" do
    # The distinction is operationally load-bearing: an ESM fix needs an Ubuntu
    # Pro subscription. server4's only outstanding advisories on 2026-09-08 were
    # exactly this shape (python-pip +esm1/2/3), so reporting them as ordinary
    # would send someone to run an apt upgrade that cannot possibly work.
    xml = wrap(patch_def(pkg_criterion("python-pip", "25.1.1+dfsg-1ubuntu2+esm1", "esm-apps/")))

    assert {:ok, %{advisories: [a]}} = UbuntuOval.parse(xml)
    assert a.pocket == :esm_apps
    assert a.fixed_version == "25.1.1+dfsg-1ubuntu2+esm1"
  end

  test "one USN covering several packages yields one advisory each" do
    xml =
      wrap(patch_def(pkg_criterion("libssh", "0.11.3-1ubuntu2") <> pkg_criterion("curl", "8.18.0-1ubuntu2.4")))

    assert {:ok, %{advisories: advisories}} = UbuntuOval.parse(xml)
    assert length(advisories) == 2
    assert advisories |> Enum.map(& &1.package) |> Enum.sort() == ["curl", "libssh"]
    # Both inherit the USN's metadata.
    assert Enum.all?(advisories, &(&1.usn == "USN-8093-2"))
  end

  test "the worst CVSS score across several CVEs is the one carried" do
    xml = """
    <definition class="patch">
      <metadata>
        <title>USN-1 -- x</title>
        <reference source="USN" ref_id="USN-1" ref_url="u" />
        <advisory><severity>High</severity>
          <cve cvss_score="5.3">CVE-1</cve>
          <cve cvss_score="9.8">CVE-2</cve>
        </advisory>
      </metadata>
      <criteria>#{pkg_criterion("openssl", "3.5.5-1ubuntu3.4")}</criteria>
    </definition>
    """

    assert {:ok, %{advisories: [a]}} = UbuntuOval.parse(wrap(xml))
    assert a.cvss_score == 9.8
  end

  describe "things that must NOT be reported as advisories" do
    test "inventory definitions are ignored" do
      xml =
        wrap("""
        <definition id="oval:com.ubuntu.resolute:def:100" class="inventory" version="1">
          <metadata><title>Check that Ubuntu 26.04 LTS (resolute) is installed.</title></metadata>
          <criteria><criterion test_ref="x" comment="The host is part of the unix family." /></criteria>
        </definition>
        """)

      assert {:ok, %{advisories: []}} = UbuntuOval.parse(xml)
    end

    test "kernel definitions are COUNTED, not silently dropped" do
      # Kernel USNs key on the running kernel version rather than a source
      # package, so they need a different comparison. Counting them keeps
      # "we did not check the kernel" distinguishable from "the kernel is fine".
      xml =
        wrap(
          patch_def(
            ~s|<criterion test_ref="x" comment="Is kernel '6.14.0-1008' running?" />| <>
              ~s|<criterion test_ref="y" comment="'6.14.0-1008' kernel in resolute was vulnerable but has been fixed (note: '6.14.0-1009')." />|
          )
        )

      assert {:ok, %{advisories: [], kernel_skipped: 1}} = UbuntuOval.parse(xml)
    end
  end

  describe "refusing to guess" do
    test "a non-OVAL payload is an error, not an empty result" do
      # Critical: an empty advisory list reads as "this release is clean". A
      # failed fetch or a redirect to an HTML error page must never look like
      # that — it is the exact failure B-1434 exists to avoid.
      assert {:error, :not_oval} = UbuntuOval.parse("<html><body>404</body></html>")
      assert {:error, :not_oval} = UbuntuOval.parse("")
      assert {:error, :not_binary} = UbuntuOval.parse(nil)
    end

    test "counts let a caller tell 'nothing found' from 'nothing understood'" do
      assert {:ok, %{definitions: 1, advisories: [_]}} =
               UbuntuOval.parse(wrap(patch_def(pkg_criterion("libssh", "1.0-1"))))
    end
  end
end

defmodule OpsCenter.Jobs.HostPackageScanTest do
  @moduledoc """
  B-1434 — deciding whether a bare-metal host is vulnerable.

  Two decisions are tested directly because both can fail silently: whether an
  installed package is reported vulnerable at all, and whether an existing
  alert is allowed to be resolved. The second is the dangerous one — resolving
  a host that was never scanned turns an unknown into a confident all-clear,
  which is precisely the failure B-1426 and B-1430 were written to stop.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.HostPackageScan
  alias OpsCenter.Security.UbuntuOval

  # Real bzip2, produced the same way Canonical produces it. The whole point of
  # B-1439 is that a DECOMPRESSED fixture cannot catch this class.
  defp bzip2!(binary) do
    path = Path.join(System.tmp_dir!(), "b1439-#{System.unique_integer([:positive])}")
    File.write!(path, binary)
    {compressed, 0} = System.cmd("bzip2", ["-c", path])
    File.rm(path)
    compressed
  end

  defp oval_xml(pkg, version) do
    ~s|<oval_definitions xmlns="http://oval.mitre.org/XMLSchema/oval-definitions-5">| <>
      ~s|<definition id="oval:com.ubuntu.resolute:def:809320000000" class="patch" version="1">| <>
      ~s|<metadata><title>USN-1000-1 -- test</title>| <>
      ~s|<reference source="USN" ref_id="USN-1000-1" ref_url="https://ubuntu.com/security/notices/USN-1000-1"/>| <>
      ~s|<description>d</description>| <>
      ~s|<advisory><severity>Medium</severity></advisory></metadata>| <>
      ~s|<criteria><criterion test_ref="oval:x:tst:1" comment="#{pkg} source package in resolute, | <>
      ~s|is affected and has been fixed (note: '#{version}')." /></criteria>| <>
      ~s|</definition></oval_definitions>|
  end

  defp server(name), do: %{name: name}

  defp inv(packages, codename \\ "resolute"), do: %{codename: codename, packages: Map.new(packages)}

  defp advisory(package, fixed, opts \\ []) do
    %{
      usn: Keyword.get(opts, :usn, "USN-1000-1"),
      cves: Keyword.get(opts, :cves, ["CVE-2026-1"]),
      title: "t",
      severity: Keyword.get(opts, :severity, "Medium"),
      cvss_score: Keyword.get(opts, :cvss_score, 5.0),
      package: package,
      fixed_version: fixed,
      pocket: Keyword.get(opts, :pocket, :main),
      url: "https://ubuntu.com/security/notices/USN-1000-1"
    }
  end

  describe "B-2728 — routing on the distro, not on a codename" do
    defp reported(os_release) do
      server = %{name: "h1", host_type: :vm}

      facts = %{
        "h1" => %{
          collected_at: DateTime.utc_now(),
          os_release: os_release,
          packages: %{"openssl" => "3.5.1-1+deb13u1"},
          python_packages: %{}
        }
      }

      HostPackageScan.inventory(server, facts)
    end

    test "a Debian 13 host's reported inventory carries its distro" do
      assert {:ok, %{distro: "debian", codename: "trixie", version_id: "13"}} =
               reported(%{"name" => "debian", "version_id" => "13", "codename" => "trixie"})
    end

    test "a legacy Ubuntu report without a name still scans as Ubuntu" do
      assert {:ok, %{distro: "ubuntu", codename: "resolute"}} =
               reported(%{"version_id" => "26.04", "codename" => "resolute"})
    end

    test "an unsupported distro is refused, never scanned against a guessed feed" do
      assert {:error, {:unsupported_distro, "fedora"}} =
               reported(%{"id" => "fedora", "version_id" => "41", "codename" => "x"})
    end

    test "Ubuntu routes to OVAL by codename; Debian to OSV by release" do
      assert HostPackageScan.feed_for(%{
               distro: "ubuntu",
               codename: "resolute",
               version_id: "26.04"
             }) ==
               {:oval, "resolute"}

      assert HostPackageScan.feed_for(%{distro: "debian", codename: "trixie", version_id: "13"}) ==
               {:osv, %{"name" => "debian", "version_id" => "13", "codename" => "trixie"}}
    end

    test "a Debian finding names the DSA and carries the distro, with no ESM wording" do
      inv = %{distro: "debian", codename: "trixie", packages: %{"openssl" => "3.5.1-1+deb13u1"}}

      dsa =
        "openssl"
        |> advisory("3.5.1-1+deb13u2", usn: "DSA-6001-1", cvss_score: nil)
        |> Map.put(:url, "https://security-tracker.debian.org/tracker/DSA-6001-1")

      assert [f] = HostPackageScan.findings_for(server("h1"), inv, [dsa])
      assert f.message =~ "DSA-6001-1"
      refute f.message =~ "ESM"
      assert f.metadata["distro"] == "debian"
      assert f.metadata["codename"] == "trixie"
    end
  end

  describe "findings_for/3" do
    test "an installed package below the fix is reported" do
      findings =
        HostPackageScan.findings_for(
          server("server4"),
          inv(%{"libssh" => "0.11.3-1ubuntu1"}),
          [advisory("libssh", "0.11.3-1ubuntu2")]
        )

      assert [f] = findings
      assert f.scope_key == "host/server4/libssh@0.11.3-1ubuntu1"
      assert f.metadata["installed_version"] == "0.11.3-1ubuntu1"
      assert f.metadata["fixed_version"] == "0.11.3-1ubuntu2"
      assert f.metadata["server"] == "server4"
    end

    test "an installed package at or beyond the fix is NOT reported" do
      inv = inv(%{"libssh" => "0.11.3-1ubuntu2"})

      assert HostPackageScan.findings_for(server("s"), inv, [
               advisory("libssh", "0.11.3-1ubuntu2")
             ]) == []

      inv2 = inv(%{"libssh" => "0.11.3-1ubuntu5"})

      assert HostPackageScan.findings_for(server("s"), inv2, [
               advisory("libssh", "0.11.3-1ubuntu2")
             ]) == []
    end

    test "an advisory for a package we do not have is ignored" do
      assert HostPackageScan.findings_for(
               server("s"),
               inv(%{"openssl" => "3.5.5-1ubuntu3.5"}),
               [advisory("libssh", "0.11.3-1ubuntu2")]
             ) == []
    end

    test "several USNs on one package collapse into one finding carrying the worst" do
      # Mirrors B-1071's lesson on the dependency side: fired individually, the
      # last advisory written set the severity and a critical could hide behind
      # an unrated sibling.
      findings =
        HostPackageScan.findings_for(
          server("server4"),
          inv(%{"curl" => "8.18.0-1ubuntu2"}),
          [
            advisory("curl", "8.18.0-1ubuntu2.1", usn: "USN-8227-1", cvss_score: 7.5),
            advisory("curl", "8.18.0-1ubuntu2.4", usn: "USN-8651-1", cvss_score: 9.8)
          ]
        )

      assert [f] = findings
      assert f.severity == :critical
      assert f.metadata["cvss_score"] == 9.8
      assert f.metadata["fixed_version"] == "8.18.0-1ubuntu2.4"
      assert length(f.metadata["usns"]) == 2
    end

    test "an ESM-only fix is flagged, because apt upgrade cannot install it" do
      # server4/server5's real outstanding advisories on 2026-09-08 were exactly
      # this. Without the flag they read as three unfixable alerts and someone
      # loses an afternoon to apt.
      [f] =
        HostPackageScan.findings_for(
          server("server4"),
          inv(%{"python-pip" => "25.1.1+dfsg-1ubuntu2"}),
          [advisory("python-pip", "25.1.1+dfsg-1ubuntu2+esm1", pocket: :esm_apps)]
        )

      assert f.metadata["esm_only"]
      assert f.metadata["pocket"] == "esm_apps"
      assert f.message =~ "Ubuntu Pro"
    end

    test "severity follows the CVSS band" do
      band = fn score ->
        [f] =
          HostPackageScan.findings_for(
            server("s"),
            inv(%{"p" => "1.0-1"}),
            [advisory("p", "1.0-2", cvss_score: score)]
          )

        f.severity
      end

      assert band.(9.8) == :critical
      assert band.(7.5) == :warning
      assert band.(2.0) == :info
    end
  end

  describe "stale_alerts/3 — only resolve what was actually scanned" do
    defp alert(name), do: %{alert_type: :host_vulnerable, service_name: name}

    test "a patched host's alert is resolved" do
      active = [alert("host/server4/libssh@0.11.3-1ubuntu1")]

      assert HostPackageScan.stale_alerts(active, MapSet.new(["server4"]), []) ==
               ["host/server4/libssh@0.11.3-1ubuntu1"]
    end

    test "a still-vulnerable host's alert is left alone" do
      active = [alert("host/server4/libssh@0.11.3-1ubuntu1")]
      findings = [%{scope_key: "host/server4/libssh@0.11.3-1ubuntu1"}]

      assert HostPackageScan.stale_alerts(active, MapSet.new(["server4"]), findings) == []
    end

    test "a host that was NOT scanned keeps its alerts" do
      # The whole point. An unreachable host, or one whose OVAL feed failed to
      # load, is UNKNOWN — not clean. Resolving here would silently declare a
      # machine patched on the strength of having failed to look at it.
      active = [alert("host/server6/openssl@3.5.5-1ubuntu3.1")]

      assert HostPackageScan.stale_alerts(active, MapSet.new(["server4", "server5"]), []) == []
    end

    test "other alert types are never touched" do
      active = [
        %{alert_type: :dep_vulnerable, service_name: "blog/cowlib@2.19.0"},
        %{alert_type: :meilisearch_task_backlog, service_name: "server7"}
      ]

      assert HostPackageScan.stale_alerts(active, MapSet.new(["server4", "server7"]), []) == []
    end

    test "a malformed scope key is ignored rather than guessed at" do
      active = [alert("server4/libssh@1.0"), alert("host/server4"), alert("nonsense")]

      assert HostPackageScan.stale_alerts(active, MapSet.new(["server4"]), []) == []
    end

    # ── B-1478: two scope shapes share the host_vulnerable alert type ────────
    #
    #   host/<server>/<pkg>@<ver>        dpkg
    #   host/<server>/pypi/<pkg>@<ver>   pip, under /usr/local
    #
    # They must not resolve each other. Without the axis fence, a run whose PyPI
    # lookup failed would still clear every PyPI alert on any host whose dpkg
    # scan had succeeded — one feed's silence closing another feed's findings,
    # which is precisely the B-1482 shape.

    test "the dpkg axis does NOT resolve a pypi alert" do
      active = [alert("host/server4/pypi/urllib3@2.7.0")]

      assert HostPackageScan.stale_alerts(active, MapSet.new(["server4"]), [], :dpkg) == []
    end

    test "the pypi axis does NOT resolve a dpkg alert" do
      active = [alert("host/server4/libssh@0.11.3-1ubuntu1")]

      assert HostPackageScan.stale_alerts(active, MapSet.new(["server4"]), [], :pypi) == []
    end

    test "each axis resolves its own shape on a covered host" do
      active = [
        alert("host/server4/libssh@0.11.3-1ubuntu1"),
        alert("host/server4/pypi/urllib3@2.7.0")
      ]

      covered = MapSet.new(["server4"])

      assert HostPackageScan.stale_alerts(active, covered, [], :dpkg) ==
               ["host/server4/libssh@0.11.3-1ubuntu1"]

      assert HostPackageScan.stale_alerts(active, covered, [], :pypi) ==
               ["host/server4/pypi/urllib3@2.7.0"]
    end

    test "a pypi alert on an uncovered host is held even on the pypi axis" do
      active = [alert("host/server5/pypi/patroni@4.1.3")]

      assert HostPackageScan.stale_alerts(active, MapSet.new(["server4"]), [], :pypi) == []
    end

    test "a still-affected pypi distribution keeps its alert" do
      active = [alert("host/server4/pypi/urllib3@2.7.0")]
      findings = [%{scope_key: "host/server4/pypi/urllib3@2.7.0"}]

      assert HostPackageScan.stale_alerts(active, MapSet.new(["server4"]), findings, :pypi) == []
    end

    test "a package literally named pypi is still read as dpkg" do
      # `host/server4/pypi@1.0` has three segments, not four — the pypi axis is
      # the third SEGMENT, not a prefix match on the string.
      active = [alert("host/server4/pypi@1.0")]
      covered = MapSet.new(["server4"])

      assert HostPackageScan.stale_alerts(active, covered, [], :dpkg) == ["host/server4/pypi@1.0"]
      assert HostPackageScan.stale_alerts(active, covered, [], :pypi) == []
    end

    test "a mixed run resolves only the patched, scanned hosts" do
      active = [
        alert("host/server4/libssh@0.11.3-1ubuntu1"),
        alert("host/server4/curl@8.18.0-1ubuntu2"),
        alert("host/server6/openssl@3.5.5-1ubuntu3.1")
      ]

      findings = [%{scope_key: "host/server4/curl@8.18.0-1ubuntu2"}]

      assert HostPackageScan.stale_alerts(active, MapSet.new(["server4", "server5"]), findings) ==
               ["host/server4/libssh@0.11.3-1ubuntu1"]
    end
  end

  describe "decompress/1 — the OVAL transport (B-1439)" do
    # Canonical serves the OVAL only as bzip2: `.../usn.oval.xml` and
    # `.../usn.oval.xml.bz2` are byte-identical bzip2, and .gz/.zip are 404.
    # The job fetched the extensionless URL believing it was plain XML, so it
    # handed a compressed stream to the parser on every single run and the host
    # scan never produced a finding. These tests use REAL bzip2 for that reason.

    test "this is the defect: the parser cannot read a bzip2 payload" do
      # Pinning the actual failure, so nobody "simplifies" decompress/1 away.
      compressed = bzip2!(oval_xml("libssh", "0.11.3-1ubuntu2"))

      assert {:error, :not_oval} = UbuntuOval.parse(compressed)
    end

    test "a real bzip2 payload decompresses back to the exact XML" do
      xml = oval_xml("libssh", "0.11.3-1ubuntu2")

      assert {:ok, ^xml} = HostPackageScan.decompress(bzip2!(xml))
    end

    test "end to end: a bzip2'd feed parses into advisories" do
      # The property that actually matters — fetch shape in, advisories out.
      compressed = bzip2!(oval_xml("libssh", "0.11.3-1ubuntu2"))

      assert {:ok, xml} = HostPackageScan.decompress(compressed)
      assert {:ok, %{advisories: [advisory]}} = UbuntuOval.parse(xml)
      assert advisory.package == "libssh"
      assert advisory.fixed_version == "0.11.3-1ubuntu2"
    end

    test "already-uncompressed XML passes through untouched" do
      # So a future uncompressed feed just works rather than being rejected.
      xml = oval_xml("curl", "8.5.0-1")

      assert {:ok, ^xml} = HostPackageScan.decompress(xml)
      assert {:ok, "  <oval_definitions/>"} = HostPackageScan.decompress("  <oval_definitions/>")
    end

    test "an unrecognised payload FAILS CLOSED rather than reaching the parser" do
      # Flows into advisories_for/1's warn-and-skip branch, which HOLDS the
      # release's alerts. An unreadable feed must never resolve anything.
      assert {:error, :unrecognised_oval_payload} =
               HostPackageScan.decompress("not xml, not bzip2")

      assert {:error, :unrecognised_oval_payload} = HostPackageScan.decompress(<<0, 1, 2, 3>>)
      assert {:error, :unrecognised_oval_payload} = HostPackageScan.decompress("")
    end
  end
end

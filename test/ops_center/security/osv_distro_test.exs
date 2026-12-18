defmodule OpsCenter.Security.OsvDistroTest do
  @moduledoc """
  B-2711 / B-2728 — one OSV client for every distro ecosystem.

  The Debian records below follow the OSV schema as Debian's export publishes
  it (`DSA-*` / `DEBIAN-CVE-*` ids, ecosystem `Debian:13`, source-package names,
  an ECOSYSTEM range ending in `fixed`). They are constructed, not captured: the
  Ubuntu side is covered by real fixtures in `osv_ubuntu_test.exs`, which runs
  through the same classifier.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Security.OsvDistro

  @debian %{"name" => "debian", "version_id" => "13"}

  defp dsa_record do
    %{
      "id" => "DSA-6001-1",
      "aliases" => ["CVE-2026-1111", "CVE-2026-2222"],
      "references" => [
        %{"type" => "ADVISORY", "url" => "https://security-tracker.debian.org/tracker/DSA-6001-1"}
      ],
      "affected" => [
        %{
          "package" => %{
            "name" => "openssl",
            "ecosystem" => "Debian:13",
            "purl" => "pkg:deb/debian/openssl?arch=source"
          },
          "ranges" => [
            %{
              "type" => "ECOSYSTEM",
              "events" => [%{"introduced" => "0"}, %{"fixed" => "3.5.1-1+deb13u2"}]
            }
          ]
        },
        # Same package on the previous release: must NOT be picked for a 13 host.
        %{
          "package" => %{"name" => "openssl", "ecosystem" => "Debian:12"},
          "ranges" => [
            %{
              "type" => "ECOSYSTEM",
              "events" => [%{"introduced" => "0"}, %{"fixed" => "3.0.17-1~deb12u3"}]
            }
          ]
        }
      ]
    }
  end

  defp unfixed_record do
    %{
      "id" => "DEBIAN-CVE-2026-3333",
      "upstream" => ["CVE-2026-3333"],
      "affected" => [
        %{
          "package" => %{"name" => "libxml2", "ecosystem" => "Debian:13"},
          "ranges" => [%{"type" => "ECOSYSTEM", "events" => [%{"introduced" => "0"}]}]
        }
      ]
    }
  end

  # A release-13 lookalike must not match: substring matching on "13" would
  # pick up `Debian:13` for a hypothetical `Ubuntu:13.10` and vice versa.
  defp other_release_only do
    %{
      "id" => "DSA-5999-1",
      "aliases" => ["CVE-2025-9999"],
      "affected" => [
        %{
          "package" => %{"name" => "curl", "ecosystem" => "Debian:12"},
          "ranges" => [
            %{
              "type" => "ECOSYSTEM",
              "events" => [%{"introduced" => "0"}, %{"fixed" => "7.88.1-10+deb12u99"}]
            }
          ]
        }
      ]
    }
  end

  test "a Debian host below the DSA fix gets an actionable advisory keyed on the DSA" do
    packages = %{"openssl" => "3.5.1-1+deb13u1"}
    hits = [{"openssl", "DSA-6001-1"}]

    assert %{actionable: [adv], exposure: []} =
             OsvDistro.classify(@debian, packages, hits, %{"DSA-6001-1" => dsa_record()})

    assert adv.usn == "DSA-6001-1"
    assert adv.package == "openssl"
    assert adv.fixed_version == "3.5.1-1+deb13u2"
    assert adv.pocket == :main
    assert adv.cves == ["CVE-2026-1111", "CVE-2026-2222"]
    assert adv.url =~ "security-tracker.debian.org"
  end

  test "a host already at the fix is not reported" do
    packages = %{"openssl" => "3.5.1-1+deb13u2"}

    assert %{actionable: [], exposure: []} =
             OsvDistro.classify(@debian, packages, [{"openssl", "DSA-6001-1"}], %{
               "DSA-6001-1" => dsa_record()
             })
  end

  test "no fix on this release is exposure, never a finding" do
    packages = %{"libxml2" => "2.12.7+dfsg-1"}
    id = "DEBIAN-CVE-2026-3333"

    assert %{actionable: [], exposure: [exp]} =
             OsvDistro.classify(@debian, packages, [{"libxml2", id}], %{id => unfixed_record()})

    assert exp.cves == ["CVE-2026-3333"]
  end

  test "an entry for another release is ignored" do
    packages = %{"curl" => "8.14.1-2"}

    assert %{actionable: [], exposure: []} =
             OsvDistro.classify(@debian, packages, [{"curl", "DSA-5999-1"}], %{
               "DSA-5999-1" => other_release_only()
             })
  end

  test "the ecosystem string the batch query uses" do
    assert {:ok, "Debian:13"} = OsvDistro.ecosystem(@debian)

    assert {:ok, "Ubuntu:26.04"} =
             OsvDistro.ecosystem(%{"name" => "ubuntu", "version_id" => "26.04"})

    assert {:error, _} = OsvDistro.ecosystem(%{"name" => "debian", "version_id" => nil})
  end
end

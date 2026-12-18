defmodule OpsCenter.Jobs.HostVulnerableRecheckTest do
  @moduledoc """
  The resolve-only recheck: a host_vulnerable alert clears as soon as the fix
  is installed — and ONLY then. The branches that matter are the ones that
  decide NOT to resolve (unknown host, removed package, a second USN whose fix
  is not yet installed).
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Jobs.HostPackageScan
  alias OpsCenter.Jobs.HostVulnerableRecheck, as: Recheck

  defp alert(server, pkg, installed, meta \\ %{}) do
    %{
      service_name: "host/#{server}/#{pkg}@#{installed}",
      metadata:
        Map.merge(
          %{
            "package" => pkg,
            "installed_version" => installed,
            "fixed_version" => "2.10.1-4ubuntu1.1"
          },
          meta
        )
    }
  end

  defp inv(pkgs), do: {:ok, %{codename: "resolute", packages: Map.new(pkgs)}}

  test "the installed fix resolves the alert (server5 pyjwt, 2026-09-29)" do
    a = alert("server5", "pyjwt", "2.10.1-4ubuntu1")

    assert Recheck.resolvable([a], %{"server5" => inv([{"pyjwt", "2.10.1-4ubuntu1.1"}])}) ==
             ["host/server5/pyjwt@2.10.1-4ubuntu1"]
  end

  test "still below the fix → held" do
    a = alert("server5", "pyjwt", "2.10.1-4ubuntu1")
    assert Recheck.resolvable([a], %{"server5" => inv([{"pyjwt", "2.10.1-4ubuntu1"}])}) == []
  end

  test "every USN's fix must be installed, not just the worst one's" do
    a =
      alert("server5", "curl", "8.18.0-1ubuntu2.3", %{
        "fixed_version" => "8.18.0-1ubuntu2.4",
        "fixed_versions" => ["8.18.0-1ubuntu2.4", "8.18.0-1ubuntu2.5"]
      })

    assert Recheck.resolvable([a], %{"server5" => inv([{"curl", "8.18.0-1ubuntu2.4"}])}) == []

    assert Recheck.resolvable([a], %{"server5" => inv([{"curl", "8.18.0-1ubuntu2.5"}])}) ==
             ["host/server5/curl@8.18.0-1ubuntu2.3"]
  end

  test "an unreadable host, a removed package, or no fixed version → held" do
    a = alert("server5", "pyjwt", "2.10.1-4ubuntu1")

    assert Recheck.resolvable([a], %{"server5" => {:error, :nodedown}}) == []
    assert Recheck.resolvable([a], %{}) == []
    assert Recheck.resolvable([a], %{"server5" => inv([])}) == []

    bare = %{a | metadata: Map.delete(a.metadata, "fixed_version")}
    assert Recheck.resolvable([bare], %{"server5" => inv([{"pyjwt", "9"}])}) == []
  end

  test "the scan now records every USN's fixed version on the alert" do
    adv = fn fixed, score ->
      %{
        usn: "USN-#{fixed}",
        cves: [],
        title: "t",
        severity: "Medium",
        cvss_score: score,
        package: "curl",
        fixed_version: fixed,
        pocket: :main,
        url: "u"
      }
    end

    [f] =
      HostPackageScan.findings_for(
        %{name: "server4"},
        %{codename: "resolute", packages: %{"curl" => "8.18.0-1ubuntu2.3"}},
        [adv.("8.18.0-1ubuntu2.4", 7.0), adv.("8.18.0-1ubuntu2.5", 5.0)]
      )

    assert Enum.sort(f.metadata["fixed_versions"]) == ["8.18.0-1ubuntu2.4", "8.18.0-1ubuntu2.5"]
  end
end

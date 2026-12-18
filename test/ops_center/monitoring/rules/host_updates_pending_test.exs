defmodule OpsCenter.Monitoring.Rules.HostUpdatesPendingTest do
  @moduledoc """
  B-1063 — the scheduled-bounce signal.

  The fleet installs updates and never reboots, so "patched" and "running the
  patch" drift apart with nothing measuring the gap. server4 was 83 days and
  eight releases behind when it died of a kernel bug the installed kernel had
  moved past, and every other host was behind at the same moment.

  The case that carries the most weight here is `nil is not an all-clear`: this
  rule reads two nullable facts, and a host that cannot answer must stay silent
  rather than be reported as current.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.HostUpdatesPending

  @now ~U[2026-09-03 12:00:00Z]
  @fresh ~U[2026-09-03 11:59:00Z]
  @stale ~U[2026-09-03 11:00:00Z]

  defp fact(name, attrs, collected_at \\ @fresh) do
    Map.merge(
      %{
        server_name: name,
        collected_at: collected_at,
        kernel_stale: false,
        reboot_required: false,
        updates: %{}
      },
      attrs
    )
  end

  describe "fires when a host is behind" do
    test "a stale kernel names both versions" do
      # The real numbers from the incident.
      facts = [
        fact("server5", %{
          kernel_stale: true,
          updates: %{
            "kernel_running" => "7.0.0-22-generic",
            "kernel_installed" => "7.0.0-30-generic"
          }
        })
      ]

      [f] = HostUpdatesPending.findings(facts, @now)

      assert f.scope_key == "server5"
      assert f.severity == :warning
      assert f.message =~ "7.0.0-22-generic"
      assert f.message =~ "7.0.0-30-generic"
      assert f.metadata["kernel_running"] == "7.0.0-22-generic"
      assert f.metadata["kernel_installed"] == "7.0.0-30-generic"
    end

    test "the distro marker alone is enough, and names the packages" do
      # Catches the non-kernel cases (libc, dbus) a kernel comparison misses.
      facts = [
        fact("server6", %{
          reboot_required: true,
          updates: %{"reboot_required_pkgs" => ["libc6", "dbus"]}
        })
      ]

      [f] = HostUpdatesPending.findings(facts, @now)
      assert f.message =~ "libc6"
      assert f.metadata["reboot_required_pkgs"] == ["libc6", "dbus"]
    end

    test "both conditions are reported together, not as two alerts" do
      facts = [
        fact("server7", %{
          kernel_stale: true,
          reboot_required: true,
          updates: %{
            "kernel_running" => "7.0.0-28-generic",
            "kernel_installed" => "7.0.0-30-generic",
            "reboot_required_pkgs" => ["libc6"]
          }
        })
      ]

      assert [f] = HostUpdatesPending.findings(facts, @now)
      assert f.message =~ "7.0.0-28-generic"
      assert f.message =~ "libc6"
    end

    test "one finding per host, each scoped to itself" do
      # So rebooting one host resolves only its own row.
      facts = [
        fact("server5", %{kernel_stale: true}),
        fact("server6", %{kernel_stale: true}),
        fact("server4", %{})
      ]

      assert facts
             |> HostUpdatesPending.findings(@now)
             |> Enum.map(& &1.scope_key)
             |> Enum.sort() == ["server5", "server6"]
    end
  end

  describe "what must stay silent" do
    test "an up-to-date host" do
      facts = [
        fact("server4", %{
          updates: %{
            "kernel_running" => "7.0.0-30-generic",
            "kernel_installed" => "7.0.0-30-generic"
          }
        })
      ]

      assert HostUpdatesPending.findings(facts, @now) == []
    end

    test "nil is not an all-clear, and is not a finding either" do
      # A fusebox too old to report `updates` sends neither flag. Firing would
      # be wrong; recording it as up-to-date would be worse. Silence is correct.
      facts = [fact("server3", %{kernel_stale: nil, reboot_required: nil, updates: %{}})]
      assert HostUpdatesPending.findings(facts, @now) == []
    end

    test "a stale host_facts row is skipped — that is HostSilent's job" do
      # Judging a frozen row would keep this alert lit on a host that may
      # already have been rebooted.
      facts = [fact("server6", %{kernel_stale: true}, @stale)]
      assert HostUpdatesPending.findings(facts, @now) == []
    end

    test "a row with no collected_at is skipped rather than assumed fresh" do
      facts = [fact("server6", %{kernel_stale: true, collected_at: nil})]
      assert HostUpdatesPending.findings(facts, @now) == []
    end
  end

  describe "it clears" do
    test "the same host stops firing once it is running what it has installed" do
      # The shadow week exists to confirm exactly this: the alert is a standing
      # owed-work row, so it has to resolve on reboot or it becomes furniture.
      before = [
        fact("server5", %{
          kernel_stale: true,
          updates: %{
            "kernel_running" => "7.0.0-22-generic",
            "kernel_installed" => "7.0.0-30-generic"
          }
        })
      ]

      after_reboot = [
        fact("server5", %{
          kernel_stale: false,
          updates: %{
            "kernel_running" => "7.0.0-30-generic",
            "kernel_installed" => "7.0.0-30-generic"
          }
        })
      ]

      assert [_] = HostUpdatesPending.findings(before, @now)
      assert HostUpdatesPending.findings(after_reboot, @now) == []
    end
  end

  describe "restart-required (B-1071): the case reboot-required cannot see" do
    # A libssl/libgcrypt/zlib upgrade sets NO reboot marker, but every
    # long-running process keeps the old mapping until restarted. On 2026-09-01/02
    # the fleet installed exactly those packages; haproxy, postgres, pgbouncer and
    # meili would have carried the superseded crypto until the next bounce, with
    # every signal we had reading green.
    defp scan(attrs, scan_age_s \\ 600) do
      fact("server5", %{
        updates:
          Map.merge(
            %{"package_scan_age_s" => scan_age_s},
            attrs
          )
      })
    end

    test "services running superseded libraries fire on their own" do
      # No stale kernel, no reboot marker — this must still be reported.
      [f] =
        HostUpdatesPending.findings(
          [scan(%{"services_need_restart" => ["haproxy.service", "postgresql@17-main.service"]})],
          @now
        )

      assert f.severity == :warning
      assert f.message =~ "haproxy.service"
      assert f.message =~ "RESTART, not a reboot"

      assert f.metadata["services_need_restart"] == [
               "haproxy.service",
               "postgresql@17-main.service"
             ]

      # B-1816: a restart-only host names the restart action, not a reboot.
      assert f.metadata["remediation"]["action"] == "restart_host_unit"

      # B-3219: the hint must agree with that metadata — no "schedule a bounce".
      assert f.metadata["remediation_hint"] =~ "UnitRestartCampaign"
      refute f.metadata["remediation_hint"] =~ "schedule a bounce"
    end

    test "B-3219: unadvertised units are deferred to reboot, not permanently amber" do
      [f] =
        HostUpdatesPending.findings(
          [
            scan(%{
              "services_need_restart" => [
                "dbus.service",
                "polkit.service",
                "networkd-dispatcher.service"
              ]
            })
          ],
          @now
        )

      assert f.severity == :info
      assert f.metadata["services_need_restart"] == []

      assert f.metadata["deferred_to_reboot"] == [
               "dbus.service",
               "polkit.service",
               "networkd-dispatcher.service"
             ]

      assert f.metadata["remediation_hint"] =~ "info-level"
      assert f.metadata["remediation"]["owner"] == "human"
      assert f.metadata["remediation"]["action"] == nil
    end

    test "config left for review by a package upgrade fires" do
      # dpkg kept OUR conffile and wrote theirs as .dpkg-dist. This is the
      # review that unpinning falco traded for.
      [f] =
        HostUpdatesPending.findings(
          [scan(%{"config_review_pending" => ["/etc/falco/falco_rules.yaml.dpkg-dist"]})],
          @now
        )

      assert f.message =~ "falco_rules.yaml.dpkg-dist"
      assert f.message =~ "review"
    end

    test "a STALE scan is not an all-clear and is not a finding either" do
      # The scan runs hourly on its own timer; a scanner that died last week
      # still ships parseable numbers that were true then. Past the bound they
      # are ignored — neither believed nor inverted into a breach.
      assert HostUpdatesPending.findings(
               [scan(%{"services_need_restart" => ["haproxy.service"]}, 100_000)],
               @now
             ) == []
    end

    test "a missing scan age is not trusted" do
      assert HostUpdatesPending.findings(
               [scan(%{"services_need_restart" => ["haproxy.service"]}, nil)],
               @now
             ) == []
    end

    test "kernel staleness and restart-required are reported together, not as two alerts" do
      facts = [
        fact("server5", %{
          kernel_stale: true,
          updates: %{
            "package_scan_age_s" => 600,
            "kernel_running" => "7.0.0-30-generic",
            "kernel_installed" => "7.0.0-31-generic",
            "services_need_restart" => ["haproxy.service"]
          }
        })
      ]

      assert [f] = HostUpdatesPending.findings(facts, @now)
      assert f.message =~ "7.0.0-31-generic"
      assert f.message =~ "haproxy.service"
      # A reboot restarts everything: the rule default (reboot_host) stands.
      refute Map.has_key?(f.metadata, "remediation")
    end

    test "an empty restart list on a fresh scan stays silent" do
      assert HostUpdatesPending.findings([scan(%{"services_need_restart" => []})], @now) == []
    end

    test "needrestart availability is carried so 'nothing' can be told from 'cannot tell'" do
      # Absent needrestart yields an empty list either way, and only one of those
      # is good news. The four bare-metal hosts had none until B-1071.
      [f] =
        HostUpdatesPending.findings(
          [
            scan(%{
              "needrestart_available" => false,
              "services_need_restart" => [],
              "config_review_pending" => ["/etc/x.dpkg-dist"]
            })
          ],
          @now
        )

      assert f.metadata["needrestart_available"] == false
    end
  end
end

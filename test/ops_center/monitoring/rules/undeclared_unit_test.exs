defmodule OpsCenter.Monitoring.Rules.UndeclaredUnitTest do
  @moduledoc """
  B-836 — default-deny for host units.

  The cases that matter are the ones the fleet actually produced on 2026-07-30:
  a templated instance (`user@0.service`), a distro-packaged unit that a
  vendor-path filter would have wrongly dropped (`epmd.service` on the build
  hosts only), and the two genuine residues.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Monitoring.Rules.UndeclaredUnit

  defp svc(name, opts \\ []) do
    %{
      name: name,
      hosts: Keyword.get(opts, :hosts, []),
      kind: Keyword.get(opts, :kind, :ignored),
      enabled: Keyword.get(opts, :enabled, true)
    }
  end

  defp unit(name, path), do: %{"unit" => name, "fragment_path" => path}

  describe "declared units are silent" do
    test "an exact name match on the right host" do
      units = [unit("fusebox.service", "/etc/systemd/system/fusebox.service")]
      services = [svc("fusebox.service", hosts: ["server4"], kind: :host_unit)]

      assert UndeclaredUnit.findings_for("server4", units, services) == []
    end

    test "an empty hosts list means anywhere" do
      units = [unit("chrony.service", "/usr/lib/systemd/system/chrony.service")]

      assert UndeclaredUnit.findings_for("server7", units, [svc("chrony.service")]) == []
    end

    test "a templated instance is covered by ONE declaration of its template" do
      # systemd reports the TEMPLATE's FragmentPath for every instance, so
      # `user@.service` covers user@0, user@1000 and anything future — without
      # this rule knowing systemd's naming rules.
      units = [
        unit("user@0.service", "/usr/lib/systemd/system/user@.service"),
        unit("user@1000.service", "/usr/lib/systemd/system/user@.service")
      ]

      assert UndeclaredUnit.findings_for("server4", units, [svc("user@.service")]) == []
    end

    test "a PARKED declaration still counts as declared" do
      # enabled: false says "do not check its liveness", not "pretend it is
      # unknown". Same judgement as UndeclaredVm.
      units = [unit("victorialogs.service", "/etc/systemd/system/victorialogs.service")]
      services = [svc("victorialogs.service", enabled: false, kind: :host_unit)]

      assert UndeclaredUnit.findings_for("server6", units, services) == []
    end
  end

  describe "undeclared units are found" do
    test "a locally-installed unit nobody declared" do
      # The real 2026-07-30 residue: masked by Ansible, running since 2026-06-23.
      units = [
        unit(
          "falcoctl-artifact-follow.service",
          "/etc/systemd/system/falcoctl-artifact-follow.service"
        )
      ]

      assert [f] = UndeclaredUnit.findings_for("server4", units, [])
      assert f.severity == :info
      assert f.message =~ "falcoctl-artifact-follow.service"
      assert f.message =~ "locally installed"
      assert f.metadata["server"] == "server4"
    end

    test "a DISTRO-PACKAGED unit is still found — the case a vendor-path filter drops" do
      # epmd runs on server6/7 and nowhere else, and lives in /usr/lib. Filtering
      # by unit path in the daemon would have hidden exactly the asymmetry this
      # rule exists to raise.
      units = [unit("epmd.service", "/usr/lib/systemd/system/epmd.service")]

      assert [f] = UndeclaredUnit.findings_for("server6", units, [])
      assert f.message =~ "distro package"
    end

    test "declared for other hosts only is still drift here" do
      units = [unit("patroni.service", "/etc/systemd/system/patroni.service")]
      services = [svc("patroni.service", hosts: ["server4", "server5"], kind: :host_unit)]

      assert [_] = UndeclaredUnit.findings_for("server7", units, services)
    end

    test "a unit with no fragment path says so rather than guessing" do
      assert [f] = UndeclaredUnit.findings_for("server4", [unit("weird.service", nil)], [])
      assert f.message =~ "transient or generated"
    end

    test "scopes per (unit, host) so one unit on two hosts is two findings" do
      units = [unit("node_exporter.service", "/etc/systemd/system/node_exporter.service")]

      [a] = UndeclaredUnit.findings_for("server5", units, [])
      [b] = UndeclaredUnit.findings_for("server3", units, [])

      assert a.scope_key != b.scope_key
    end

    test "a template declaration does not silence an unrelated plain unit" do
      # `template_name/1` is guarded on the `@`: a renamed unit file must not be
      # able to borrow another row's name.
      units = [unit("rogue.service", "/etc/systemd/system/chrony.service")]

      assert [_] = UndeclaredUnit.findings_for("server4", units, [svc("chrony.service")])
    end
  end

  describe "fails silent" do
    test "a host that reported no inventory produces nothing" do
      # Must not read as "this host runs nothing declared" — inverting that turns
      # one stale row into a fleet-wide storm.
      assert UndeclaredUnit.findings_for("server4", [], []) == []
      assert UndeclaredUnit.findings_for("server4", nil, []) == []
    end
  end

  describe "the fleet as measured on 2026-07-30" do
    test "the declared set leaves exactly the three known residues" do
      # Every non-fusebox-vm running service on server4, verbatim from
      # `systemctl show --type=service --state=running`.
      units = [
        unit("chrony.service", "/usr/lib/systemd/system/chrony.service"),
        unit("legacy-tunnel.service", "/etc/systemd/system/legacy-tunnel.service"),
        unit("cron.service", "/usr/lib/systemd/system/cron.service"),
        unit("dbus.service", "/usr/lib/systemd/system/dbus.service"),
        unit("fail2ban.service", "/usr/lib/systemd/system/fail2ban.service"),
        unit("falco-modern-bpf.service", "/usr/lib/systemd/system/falco-modern-bpf.service"),
        unit(
          "falcoctl-artifact-follow.service",
          "/etc/systemd/system/falcoctl-artifact-follow.service"
        ),
        unit("fusebox.service", "/etc/systemd/system/fusebox.service"),
        unit("getty@tty1.service", "/usr/lib/systemd/system/getty@.service"),
        unit("haproxy.service", "/usr/lib/systemd/system/haproxy.service"),
        unit("meilisearch.service", "/run/systemd/generator/meilisearch.service"),
        unit(
          "netavark-firewalld-reload.service",
          "/usr/lib/systemd/system/netavark-firewalld-reload.service"
        ),
        unit(
          "networkd-dispatcher.service",
          "/usr/lib/systemd/system/networkd-dispatcher.service"
        ),
        unit("other-tunnel.service", "/etc/systemd/system/other-tunnel.service"),
        unit("patroni.service", "/etc/systemd/system/patroni.service"),
        unit("pg-replica-proxy.service", "/etc/systemd/system/pg-replica-proxy.service"),
        unit("pgbouncer.service", "/usr/lib/systemd/system/pgbouncer.service"),
        unit("podman.service", "/usr/lib/systemd/system/podman.service"),
        unit("polkit.service", "/usr/lib/systemd/system/polkit.service"),
        unit("rsyslog.service", "/usr/lib/systemd/system/rsyslog.service"),
        unit("ssh.service", "/usr/lib/systemd/system/ssh.service"),
        unit("systemd-journald.service", "/usr/lib/systemd/system/systemd-journald.service"),
        unit("systemd-logind.service", "/usr/lib/systemd/system/systemd-logind.service"),
        unit("systemd-networkd.service", "/usr/lib/systemd/system/systemd-networkd.service"),
        unit("systemd-resolved.service", "/usr/lib/systemd/system/systemd-resolved.service"),
        unit("systemd-udevd.service", "/usr/lib/systemd/system/systemd-udevd.service"),
        unit(
          "unattended-upgrades.service",
          "/usr/lib/systemd/system/unattended-upgrades.service"
        ),
        unit("user@0.service", "/usr/lib/systemd/system/user@.service"),
        unit("victorialogs.service", "/etc/systemd/system/victorialogs.service")
      ]

      declared =
        Enum.map(
          ~w(chrony.service cron.service dbus.service fail2ban.service getty@.service
             netavark-firewalld-reload.service networkd-dispatcher.service podman.service
             polkit.service rsyslog.service ssh.service systemd-journald.service
             systemd-logind.service systemd-networkd.service systemd-resolved.service
             systemd-udevd.service unattended-upgrades.service user@.service
             haproxy.service fusebox.service pgbouncer.service meilisearch.service
             victorialogs.service pg-replica-proxy.service falco-modern-bpf.service
             patroni.service legacy-tunnel.service other-tunnel.service),
          &svc/1
        )

      names =
        "server4"
        |> UndeclaredUnit.findings_for(units, declared)
        |> Enum.map(& &1.metadata["unit"])

      # Only the genuine residue survives — the Falco auto-updater Ansible had
      # masked but never stopped. Everything else is declared, which is what
      # "steady state is CLEAN" has to mean for a hygiene signal.
      assert names == ["falcoctl-artifact-follow.service"]
    end
  end
end

defmodule OpsCenter.ManagedServiceSeedTest do
  @moduledoc """
  B-825 — the seeded registry must match the fleet as it actually is.

  A registry that names a unit a host does not run makes `ManagedServiceDown`
  cry wolf on day one, and an always-red signal is exactly how people learn to
  skim past the day it matters (the same hazard B-819 describes for the
  permanently-DOWN `be_build_agent` backend).

  So these assert the *shape* of the declared inventory against what was
  measured on 2026-07-30 with `systemctl is-active` on each host. If the fleet
  changes, this test should fail and be updated deliberately — that is the
  point.
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureIO

  alias OpsCenter.Domain.ManagedService

  setup do
    OpsCenter.FleetSeedFixture.install()
    :ok = OpsCenter.Release.seed_managed_services()
    %{rows: ManagedService.list!(authorize?: false)}
  end

  defp by_name(rows, name), do: Enum.find(rows, &(&1.name == name))

  test "seeding is idempotent — re-running changes nothing", %{rows: rows} do
    before = length(rows)
    :ok = OpsCenter.Release.seed_managed_services()

    assert length(ManagedService.list!(authorize?: false)) == before
  end

  test "B-3215: re-seeding logs a one-line diff and reports no additions", %{rows: rows} do
    # The deploy record needs to show registry changes at a glance; per-row
    # chatter made a new declaration invisible among ~50 "declared" lines.
    output =
      capture_io(fn ->
        :ok = OpsCenter.Release.seed_managed_services()
      end)

    assert output =~
             "ManagedService seed: 0 added, #{length(rows)} updated, 0 failed"
  end

  test "the two services that were watched NOWHERE are now declared", %{rows: rows} do
    # This is the whole point of B-824/B-825. Both appeared in no watch-list,
    # because the old list was a hardcoded attribute in fusebox nobody had edited
    # since B-698.
    for name <- ["meilisearch.service", "falco-modern-bpf.service"] do
      assert by_name(rows, name), "#{name} must be declared"
    end

    # Meili is Firecracker-only: a db_voter has no fc-bridge and serves nothing.
    # build-1's Meili was removed in B-3118 (2026-12-08).
    assert Enum.sort(by_name(rows, "meilisearch.service").hosts) ==
             ~w(build-2 compute-1 compute-2)

    # Falco is NOT — it runs on voter-1 as well (B-867). Security monitoring is
    # the one thing that should cover every host, not just the ones running VMs.
    assert Enum.sort(by_name(rows, "falco-modern-bpf.service").hosts) ==
             ~w(build-1 build-2 compute-1 compute-2 voter-1)
  end

  test "B-5119: the guest resolver is declared where guests run", %{rows: rows} do
    row = by_name(rows, "unbound.service")
    assert row, "unbound.service must be declared"

    # Every Firecracker host (compute + build): the bridge gateway it binds
    # exists only there. A db_voter has no guests and runs no unbound.
    assert Enum.sort(row.hosts) == ~w(build-1 build-2 compute-1 compute-2)
    assert row.agent_restartable
    assert row.recovery =~ "unbound-checkconf"
  end

  test "patroni is declared only where it runs — compute plus the db_voter", %{rows: rows} do
    # build-1/build-2 are build hosts and run no patroni; declaring it there
    # would fire immediately and permanently.
    row = by_name(rows, "patroni.service")

    assert Enum.sort(row.hosts) == ~w(compute-1 compute-2 voter-1)
    refute "build-1" in row.hosts
    refute "build-2" in row.hosts
  end

  test "a retired service already in the registry is PARKED, not left alerting" do
    # The seed alone cannot do this: `enabled` is deliberately absent from
    # `upsert_by_name`'s `upsert_fields` (so a re-seed cannot clobber an operator
    # parking a live row by hand), which means dropping a name out of
    # `@managed_services` does NOT retire it — the row just stops being refreshed
    # and alerts forever. 
    #
    # Seeding starts from an empty test DB where the old rows do not exist, so
    # the retirement path is a no-op there. Declare a retirement and create the
    # old row first, or this asserts nothing.
    prev = Application.get_env(:ops_center, :retired_managed_services)

    Application.put_env(:ops_center, :retired_managed_services, [
      %{
        name: "legacy-tunnel.service",
        retired_on: "2026-01-01",
        superseded_by: "new-tunnel.service"
      }
    ])

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :retired_managed_services, prev),
        else: Application.delete_env(:ops_center, :retired_managed_services)
    end)

    {:ok, _} =
      ManagedService.upsert_by_name(
        %{
          name: "legacy-tunnel.service",
          kind: :host_unit,
          hosts: ["compute-1"],
          criticality: :low,
          recovery: "pre-retirement row"
        },
        authorize?: false
      )

    assert %{enabled: true} =
             by_name(ManagedService.list!(authorize?: false), "legacy-tunnel.service")

    :ok = OpsCenter.Release.seed_managed_services()

    parked = by_name(ManagedService.list!(authorize?: false), "legacy-tunnel.service")

    assert parked, "a retired row must be PARKED, never deleted — the history is the point"
    refute parked.enabled, "the retired row is still enabled, so it keeps alerting"

    assert parked.recovery =~ "new-tunnel.service",
           "the parked row should say what superseded it"
  end

  test "every row carries a recovery note", %{rows: rows} do
    # Decision D1: the registry declares HOW to bring a thing back. A row without
    # one is a row that will send an operator hunting at the worst moment.
    for row <- rows do
      assert is_binary(row.recovery) and row.recovery != "",
             "#{row.name} has no recovery note"
    end
  end

  test "chat-vm is no longer declared (B-1063 off-boarding)" do
    # The registry must match the fleet as it actually is — that is this file's
    # whole premise. XMPP was off-boarded, so a declared `chat-vm` row would make
    # ManagedServiceDown cry wolf forever about a service that does not exist.
    refute Enum.any?(ManagedService.list!(authorize?: false), &(&1.name == "chat-vm"))
  end

  test "patroni's recovery warns against the reflex action", %{rows: rows} do
    # A blind restart on the leader triggers a failover.
    assert by_name(rows, "patroni.service").recovery =~ "Do NOT blind-restart"
  end

  test "B-860: the bus-activated furniture is declared, or default-deny chatters", %{rows: rows} do
    # These are not running at seed time, so a `systemctl` snapshot cannot find
    # them — they start on demand and exit within about a minute. UndeclaredUnit
    # sees each appearance as a new undeclared service, so an omission here does
    # not sit red, it FLAPS: packagekit raised and resolved on all four hosts
    # every ~5 minutes from the moment B-836 shipped until this landed.
    for name <-
          ~w(packagekit.service systemd-hostnamed.service systemd-localed.service systemd-timedated.service) do
      row = by_name(rows, name)

      assert row, "#{name} must be declared or default-deny will chatter on every activation"
      assert row.kind == :ignored
      # Empty hosts == anywhere: these can surface on any host, and enumerating
      # the fleet would just be another list to keep in sync.
      assert row.hosts == []
    end
  end

  test "B-860: the bus-activated rows say WHY, and do not claim to be always-present", %{
    rows: rows
  } do
    # A silencing decision is only on the record if its reason is true. The stock
    # base-OS reason says "present on every host", which is precisely what these
    # are not — and that wrong reason is what would send the next operator
    # looking for a service that is legitimately absent.
    reason = by_name(rows, "packagekit.service").liveness["reason"]

    assert reason =~ "BUS-ACTIVATED"
    assert reason =~ "on demand"
    refute reason =~ "present on every host"

    # The always-present furniture keeps the original reason.
    assert by_name(rows, "ssh.service").liveness["reason"] =~ "present on every host"
  end

  test "B-867: voter-1's real running set leaves exactly ONE deliberate residue", %{rows: rows} do
    # Measured on voter-1 2026-08-01, once the reporter began sending its whole
    # running set so default-deny applies to it at all (it was exempt before —
    # UndeclaredUnit fails silent on an empty list, by design).
    #
    # Turning a signal on means owning what it finds. Everything here is either
    # declared furniture, a declared service, or the ONE thing that genuinely
    # should not be running.
    server3_running = ~w(
      atd.service chrony.service cron.service dbus.service fail2ban.service
      falcoctl-artifact-follow.service falco-modern-bpf.service getty@tty1.service
      multipathd.service networkd-dispatcher.service patroni.service polkit.service
      qemu-guest-agent.service rsyslog.service serial-getty@ttyS0.service ssh.service
      systemd-journald.service systemd-logind.service systemd-networkd.service
      systemd-resolved.service systemd-udevd.service unattended-upgrades.service
      user@0.service
    )

    declared_for_server3 =
      rows
      |> Enum.filter(&(&1.hosts == [] or "voter-1" in &1.hosts))
      |> MapSet.new(& &1.name)

    # Templated instances are matched by their TEMPLATE name, exactly as
    # UndeclaredUnit does via fragment_path.
    template = fn unit ->
      case String.split(unit, "@") do
        [base, _instance] -> base <> "@.service"
        _ -> unit
      end
    end

    residue =
      Enum.reject(server3_running, fn u ->
        MapSet.member?(declared_for_server3, u) or
          MapSet.member?(declared_for_server3, template.(u))
      end)

    # falcoctl-artifact-follow is a KNOWN residue slated for removal by an
    # Ansible run (B-836 named it on compute-1/5; it is on voter-1 too). It stays
    # undeclared ON PURPOSE — the alert firing on it is the system working, and
    # declaring it as furniture would silence the one signal that matters here.
    assert residue == ["falcoctl-artifact-follow.service"],
           "unexpected undeclared units on voter-1: #{inspect(residue)}"
  end

  test "B-867: falco is declared on voter-1, not only the Firecracker hosts", %{rows: rows} do
    # It genuinely runs there. Dropping security monitoring on the host that
    # holds a raft vote and every offsite backup would be the wrong asymmetry.
    assert "voter-1" in by_name(rows, "falco-modern-bpf.service").hosts
  end

  test "the timer is declared but is not a kind the rule evaluates yet", %{rows: rows} do
    row = by_name(rows, "db-backup")

    assert row.kind == :timer
    assert row.hosts == ["voter-1"]
    # Declared so the inventory is complete; evaluation lands with B-828/Tier 2.
    # BackupStale (B-821) already covers the actual staleness signal.
    assert row.liveness["max_success_age_seconds"] == 129_600
  end

  describe "B-95: units installed by shipped roles are declared" do
    defp with_env(key, value) do
      prev = Application.fetch_env(:ops_center, key)
      Application.put_env(:ops_center, key, value)

      on_exit(fn ->
        case prev do
          {:ok, v} -> Application.put_env(:ops_center, key, v)
          :error -> Application.delete_env(:ops_center, key)
        end
      end)
    end

    defp reseed do
      :ok = OpsCenter.Release.seed_managed_services()
      ManagedService.list!(authorize?: false)
    end

    test "the SQL and Redis units are declared on the hosts the control plane administers" do
      with_env(:mariadb_hosts, %{
        "compute-2" => %{"host" => "192.0.2.2", "port" => 3306},
        "compute-1" => %{"host" => "192.0.2.1", "port" => 3306}
      })

      with_env(:redis_hosts, %{"compute-1" => %{"host" => "192.0.2.1", "port" => 6380}})

      rows = reseed()

      sql = by_name(rows, "mariadb.service")
      assert sql.kind == :host_unit
      assert sql.hosts == ~w(compute-1 compute-2)
      assert sql.criticality == :high

      redis = by_name(rows, "redis.service")
      assert redis.kind == :host_unit
      assert redis.hosts == ~w(compute-1)
    end

    test "no SQL or Redis row without configured hosts", %{rows: rows} do
      # The role can be turned off; a row seeded anyway would report a unit
      # that is down by design.
      refute by_name(rows, "mariadb.service")
      refute by_name(rows, "redis.service")
    end

    test "capability-scoped units follow the fleet declaration", %{rows: rows} do
      # The fixture fleet declares neither capability.
      refute by_name(rows, "mailpit.service")
      refute by_name(rows, "redis-sentinel.service")

      fleet = OpsCenter.FleetSeedFixture.config()

      servers =
        Enum.map(fleet.servers, fn
          %{name: "compute-1"} = s ->
            %{s | capabilities: ["mailpit", "redis_sentinel" | s.capabilities]}

          %{name: "voter-1"} = s ->
            %{s | capabilities: ["redis_sentinel" | s.capabilities]}

          s ->
            s
        end)

      Application.put_env(:ops_center, :fleet_seed, %{fleet | servers: servers})
      rows = reseed()

      mailpit = by_name(rows, "mailpit.service")
      assert mailpit.kind == :host_unit
      assert mailpit.hosts == ~w(compute-1)
      assert mailpit.criticality == :low

      assert by_name(rows, "redis-sentinel.service").hosts == ~w(compute-1 voter-1)
    end

    test "base-OS time sync and the distro epmd are declared on any host", %{rows: rows} do
      # A default Debian install runs systemd-timesyncd where others run chrony.
      for name <- ~w(systemd-timesyncd.service chrony.service) do
        row = by_name(rows, name)
        assert row, "#{name} must be declared"
        assert row.kind == :ignored
        assert row.hosts == []
      end

      # epmd comes with the distro Erlang the `common` role installs on every
      # BEAM host, compute hosts included.
      epmd = by_name(rows, "epmd.service")
      assert epmd.kind == :ignored
      assert epmd.hosts == []
      assert epmd.liveness["reason"] =~ "distro"
    end

    test "every quadlet container a shipped role installs has a declaration" do
      # Nothing else ties "a role installs a unit" to "a row exists": three
      # roles shipped without one and raised undeclared_unit on every install.
      declared = MapSet.new(OpsCenter.Release.declared_unit_names())

      units =
        "infrastructure/roles/*/templates/*.container.j2"
        |> Path.wildcard()
        |> Enum.map(&(Path.basename(&1, ".container.j2") <> ".service"))

      assert units != [], "no quadlet templates found: the glob is wrong"

      for unit <- units do
        assert MapSet.member?(declared, unit),
               "#{unit} is installed by a role but has no ManagedService declaration in OpsCenter.Release"
      end
    end
  end

  test "with no fleet configured only host-agnostic rows are declared" do
    Application.delete_env(:ops_center, :fleet_seed)

    Enum.each(
      ManagedService.list!(authorize?: false),
      &ManagedService.destroy!(&1, authorize?: false)
    )

    :ok = OpsCenter.Release.seed_managed_services()

    rows = ManagedService.list!(authorize?: false)
    assert rows != []
    assert Enum.all?(rows, &(&1.hosts == [])), "a host-scoped row was seeded without a fleet"
    refute by_name(rows, "patroni.service")
  end
end

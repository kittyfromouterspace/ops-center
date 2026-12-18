defmodule OpsCenter.Maintenance.DispatcherTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Maintenance.Dispatcher

  # The dispatcher's world is stubbed through the two Application-env seams
  # (nil in prod): observe/0 answers a scripted fleet, and the fusebox RPC is a
  # function that records every call and answers from a script keyed on
  # {module, function}. The maintenance_leases row lease is NOT stubbed — it
  # is the substance of the one-host-at-a-time fence and runs against the
  # real DB.

  setup do
    test_pid = self()
    calls = :ets.new(:rpc_calls, [:public, :bag])
    script = :ets.new(:rpc_script, [:public, :set])

    rpc_fun = fn node, module, function, args, _timeout ->
      :ets.insert(calls, {:call, node, module, function, args})

      # allowed_services/0 arrives with args []; key it on a placeholder.
      key_arg =
        case args do
          [] -> :ignored
          [first | _] -> first
        end

      case :ets.lookup(script, {module, function, key_arg}) do
        [{{_, _, _}, answer_fun}] -> answer_fun.()
        [] -> raise "no scripted answer for #{inspect(module)}.#{function}(#{inspect(args)})"
      end
    end

    Application.put_env(:ops_center, :maintenance_fusebox_rpc_override, rpc_fun)

    on_exit(fn ->
      Application.delete_env(:ops_center, :maintenance_fusebox_rpc_override)
      Application.delete_env(:ops_center, :maintenance_observe_override)
      Application.delete_env(:ops_center, :maintenance_verify_timeout_ms)
    end)

    {:ok, calls: calls, script: script, test_pid: test_pid}
  end

  defp script_answer(script, module, function, first_arg, answer) do
    answer_fun = if is_function(answer, 0), do: answer, else: fn -> answer end
    :ets.insert(script, {{module, function, first_arg}, answer_fun})
  end

  defp stub_fleet(hosts) do
    fleet = %{
      now: DateTime.utc_now(),
      patroni: %{reachable: true, divergent: false, members: []},
      peers: []
    }

    Application.put_env(:ops_center, :maintenance_observe_override, fn -> {hosts, fleet} end)
  end

  defp healthy_host(overrides \\ %{}) do
    Map.merge(
      %{
        server: "server6",
        status: :online,
        class: "build_hosts",
        collected_at: DateTime.utc_now(),
        kernel_stale: false,
        reboot_required: false,
        updates: %{
          "services_need_restart" => ["fail2ban.service", "podman.service"],
          "package_scan_age_s" => 100
        },
        sole_replica_projects: [],
        builds_in_flight: 0,
        runs_patroni: false
      },
      overrides
    )
  end

  # Advertise a service set; restart succeeds; unit comes back active.
  defp stub_allowed_services(script, services) do
    # allowed_services/0 takes no args — the stub keys it on :ignored.
    script_answer(script, Fusebox.Systemd, :allowed_services, :ignored, services)
  end

  defp rpc_calls(calls, function) do
    calls
    |> :ets.tab2list()
    |> Enum.filter(fn {:call, _node, _mod, fun, _args} -> fun == function end)
  end

  test "restarts an owed, advertised unit and verifies against systemd", %{
    calls: calls,
    script: script
  } do
    stub_fleet([healthy_host()])
    stub_allowed_services(script, ["fail2ban", "podman", "fusebox"])
    script_answer(script, Fusebox.Systemd, :action, :restart, :ok)
    script_answer(script, Fusebox.Systemd, :action, :is_active, {:ok, :active})

    assert {:ok, outcome} = Dispatcher.restart_unit("server6", "fail2ban.service")
    assert outcome =~ "restarted fail2ban.service on server6"
    assert outcome =~ "active"

    # restart AND verify both went to the host, in order, with the suffix-less name
    assert [{:call, _n1, Fusebox.Systemd, :action, [:restart, "fail2ban"]}] =
             calls
             |> rpc_calls(:action)
             |> Enum.filter(&match?({:call, _, _, _, [:restart, _]}, &1))

    assert [{:call, _n2, Fusebox.Systemd, :action, [:is_active, "fail2ban"]}] =
             calls
             |> rpc_calls(:action)
             |> Enum.filter(&match?({:call, _, _, _, [:is_active, _]}, &1))
  end

  test "refuses a unit the recomputed plan does not owe", %{script: script} do
    stub_fleet([healthy_host()])
    stub_allowed_services(script, ["fail2ban", "podman"])
    script_answer(script, Fusebox.Systemd, :action, :restart, :ok)
    script_answer(script, Fusebox.Systemd, :action, :is_active, {:ok, :active})

    assert {:error, {:dispatch_refused, {:unit_not_owed, "cups.service", _owed}}} =
             Dispatcher.restart_unit("server6", "cups.service")
  end

  test "B-2498: a host with pending packages but NO owed units refuses as unit_not_owed, not no_rung",
       %{calls: calls, script: script} do
    stub_fleet([
      healthy_host(%{
        updates: %{
          "services_need_restart" => [],
          "upgradable_count" => 14,
          "upgradable_security_count" => 0,
          "config_review_pending" => [],
          "package_scan_age_s" => 100
        }
      })
    ])

    stub_allowed_services(script, ["systemd-resolved"])

    assert {:error, {:dispatch_refused, {:unit_not_owed, "systemd-resolved.service", []}}} =
             Dispatcher.restart_unit("server6", "systemd-resolved.service")

    assert rpc_calls(calls, :action) == []
  end

  test "refuses a unit the host does not advertise, and never dials the restart", %{
    calls: calls,
    script: script
  } do
    stub_fleet([healthy_host()])
    stub_allowed_services(script, ["podman"])

    assert {:error, {:dispatch_refused, {:unit_not_advertised, "fail2ban.service", "server6", ["podman"]}}} =
             Dispatcher.restart_unit("server6", "fail2ban.service")

    assert rpc_calls(calls, :action) == []
  end

  test "B-2525: refuses patroni by name even when owed AND advertised, and never dials the host",
       %{calls: calls, script: script} do
    stub_fleet([
      healthy_host(%{
        updates: %{
          "services_need_restart" => ["patroni.service"],
          "upgradable_count" => 1,
          "upgradable_security_count" => 0,
          "config_review_pending" => [],
          "package_scan_age_s" => 100
        }
      })
    ])

    # B-2525 grants fusebox `systemctl restart patroni`, so a host now
    # advertises it. That must not open this path: a maintenance restart cannot
    # know whether it is bouncing the leader.
    stub_allowed_services(script, ["patroni", "fail2ban"])
    script_answer(script, Fusebox.Systemd, :action, :restart, :ok)

    assert {:error, {:dispatch_refused, {:unit_never_restarted, "patroni.service", "server6"}}} =
             Dispatcher.restart_unit("server6", "patroni.service")

    assert rpc_calls(calls, :action) == []
    assert rpc_calls(calls, :allowed_services) == []
  end

  test "refuses when the plan is blocked by a stale host fact", %{calls: calls, script: script} do
    stale = healthy_host(%{collected_at: DateTime.shift(DateTime.utc_now(), second: -400)})
    stub_fleet([stale])
    stub_allowed_services(script, ["fail2ban"])

    assert {:error, {:dispatch_refused, {:plan_blocked, blockers}}} =
             Dispatcher.restart_unit("server6", "fail2ban.service")

    assert "stale_host_fact" in blockers
    assert rpc_calls(calls, :action) == []
  end

  test "refuses an unknown server", %{script: script} do
    stub_fleet([healthy_host()])
    stub_allowed_services(script, ["fail2ban"])

    assert {:error, {:dispatch_refused, {:unknown_server, "server9"}}} =
             Dispatcher.restart_unit("server9", "fail2ban.service")
  end

  test "a failed restart is an error and verify is never attempted", %{
    calls: calls,
    script: script
  } do
    stub_fleet([healthy_host()])
    stub_allowed_services(script, ["fail2ban"])

    script_answer(
      script,
      Fusebox.Systemd,
      :action,
      :restart,
      {:error, {:systemctl_failed, 1, "boom"}}
    )

    script_answer(script, Fusebox.Systemd, :action, :is_active, {:ok, :active})

    assert {:error, {:dispatch_refused, {:restart_failed, "server6", "fail2ban.service", _}}} =
             Dispatcher.restart_unit("server6", "fail2ban.service")

    assert calls
           |> rpc_calls(:action)
           |> Enum.filter(&match?({:call, _, _, _, [:is_active, _]}, &1)) == []
  end

  test "verify tolerates badrpc while the node is down (fusebox self-restart)", %{script: script} do
    stub_fleet([
      healthy_host(%{
        updates: %{"services_need_restart" => ["fusebox.service"], "package_scan_age_s" => 100}
      })
    ])

    stub_allowed_services(script, ["fusebox"])
    script_answer(script, Fusebox.Systemd, :action, :restart, :ok)

    # Two refused answers (node mid-restart), then active.
    test_pid = self()
    counter = :counters.new(1, [])

    script_answer(script, Fusebox.Systemd, :action, :is_active, fn ->
      send(test_pid, :polled)
      n = :counters.get(counter, 1)
      :counters.add(counter, 1, 1)
      if n < 2, do: {:badrpc, :nodedown}, else: {:ok, :active}
    end)

    assert {:ok, outcome} = Dispatcher.restart_unit("server6", "fusebox.service")
    assert outcome =~ "restarted fusebox.service on server6"
    assert_received :polled
    assert_received :polled
    assert_received :polled
  end

  test "verify that never goes active fails the step", %{script: script} do
    Application.put_env(:ops_center, :maintenance_verify_timeout_ms, 100)
    stub_fleet([healthy_host()])
    stub_allowed_services(script, ["fail2ban"])
    script_answer(script, Fusebox.Systemd, :action, :restart, :ok)
    script_answer(script, Fusebox.Systemd, :action, :is_active, {:ok, :inactive})

    assert {:error, {:dispatch_refused, {:verify_timeout, "server6", "fail2ban.service", 100}}} =
             Dispatcher.restart_unit("server6", "fail2ban.service")
  end

  test "the fleet lease refuses a second concurrent dispatch", %{calls: calls, script: script} do
    stub_fleet([healthy_host()])
    stub_allowed_services(script, ["fail2ban"])
    script_answer(script, Fusebox.Systemd, :action, :restart, :ok)
    script_answer(script, Fusebox.Systemd, :action, :is_active, {:ok, :active})

    # Another dispatch holds the fleet; the dispatcher must decline.
    insert_lease("other-dispatch", expires_in: 600)

    assert {:error, :maintenance_in_progress} =
             Dispatcher.restart_unit("server6", "fail2ban.service")

    # The lease refusal happened BEFORE any RPC — nothing was dialled.
    assert rpc_calls(calls, :action) == []
  end

  test "an expired lease is stolen, not respected", %{script: script} do
    stub_fleet([healthy_host()])
    stub_allowed_services(script, ["fail2ban"])
    script_answer(script, Fusebox.Systemd, :action, :restart, :ok)
    script_answer(script, Fusebox.Systemd, :action, :is_active, {:ok, :active})

    # A crashed dispatcher's leftover lease, TTL long past.
    insert_lease("crashed-dispatch", expires_in: -60)

    assert {:ok, _outcome} = Dispatcher.restart_unit("server6", "fail2ban.service")
  end

  test "the lease row is held for the whole RPC span and released after", %{
    calls: _calls,
    script: script
  } do
    stub_fleet([healthy_host()])
    stub_allowed_services(script, ["fail2ban"])
    test_pid = self()

    script_answer(script, Fusebox.Systemd, :action, :restart, fn ->
      # B-1582 regression assertions, from INSIDE the maintenance RPC:
      # 1. the lease row exists and names this dispatch's holder — the fence is
      #    up for the whole RPC span;
      assert [holder] = lease_holders()
      send(test_pid, {:lease_holder_during_rpc, holder})

      # 2. no DB transaction rides across the RPC — under the old xact-lock
      #    design this checkout was held for the whole span and DBConnection
      #    reaped it after 15 s, killing the apply mid-flight.
      send(test_pid, {:in_transaction_during_rpc, Repo.in_transaction?()})

      :ok
    end)

    script_answer(script, Fusebox.Systemd, :action, :is_active, {:ok, :active})

    assert {:ok, _outcome} =
             Dispatcher.restart_unit("server6", "fail2ban.service", holder: "proposal:test-prop")

    assert_received {:lease_holder_during_rpc, "proposal:test-prop"}
    assert_received {:in_transaction_during_rpc, false}

    # Released afterwards — the row is gone, whoever won the outcome.
    assert lease_holders() == []
  end

  test "a crashing RPC still releases the lease", %{script: script} do
    stub_fleet([healthy_host()])
    stub_allowed_services(script, ["fail2ban"])
    script_answer(script, Fusebox.Systemd, :action, :restart, fn -> raise "boom" end)

    assert_raise RuntimeError, "boom", fn ->
      Dispatcher.restart_unit("server6", "fail2ban.service")
    end

    assert lease_holders() == []
  end

  defp insert_lease(holder, expires_in: seconds) do
    now = DateTime.utc_now()

    Repo.query!(
      "INSERT INTO maintenance_leases (name, holder, operation, acquired_at, expires_at) " <>
        "VALUES ('fleet', $1, 'test', $2, $3)",
      [holder, now, DateTime.shift(now, second: seconds)]
    )
  end

  defp lease_holders do
    %{rows: rows} = Repo.query!("SELECT holder FROM maintenance_leases WHERE name = 'fleet'")
    Enum.map(rows, fn [holder] -> holder end)
  end

  # --- B-1571: apply_updates ------------------------------------------------

  defp host_with_updates(overrides \\ %{}) do
    healthy_host(
      Map.merge(
        %{
          updates: %{
            "upgradable_count" => 2,
            "upgradable_security_count" => 1,
            "package_scan_age_s" => 100,
            "services_need_restart" => [],
            "config_review_pending" => []
          }
        },
        overrides
      )
    )
  end

  test "applies an explicit package list and reports the rollback anchor", %{
    calls: calls,
    script: script
  } do
    stub_fleet([host_with_updates()])

    script_answer(
      script,
      Fusebox.HostUpdates,
      :apply,
      ["policykit-1=126-2ubuntu0.1"],
      {:ok,
       %{
         snapshots: [
           "rpool/ROOT/ubuntu@pre-apt-b1571-x",
           "bpool/BOOT/ubuntu@pre-apt-b1571-x"
         ],
         before: [
           {"policykit-1", "126-2ubuntu0"}
         ],
         after: [
           {"policykit-1", "126-2ubuntu0.1"}
         ],
         apt_output_tail: "done"
       }}
    )

    assert {:ok, outcome} = Dispatcher.apply_updates("server6", ["policykit-1=126-2ubuntu0.1"])
    assert outcome =~ "applied 1 package spec(s) on server6"
    assert outcome =~ "1 changed"
    assert outcome =~ "policykit-1 126-2ubuntu0 → 126-2ubuntu0.1"
    assert outcome =~ "rpool/ROOT/ubuntu@pre-apt-"
    assert outcome =~ "rollback anchor"

    # The RPC went to the host with the exact list and a snapshot tag.
    assert [{:call, _n, Fusebox.HostUpdates, :apply, [["policykit-1=126-2ubuntu0.1"], opts]}] =
             rpc_calls(calls, :apply)

    assert opts[:snapshot_tag] =~ "b1571-"
  end

  test "refuses an empty package list — there is no blanket-upgrade path", %{
    calls: calls,
    script: _script
  } do
    stub_fleet([host_with_updates()])

    assert {:error, {:dispatch_refused, :empty_package_list}} =
             Dispatcher.apply_updates("server6", [])

    assert rpc_calls(calls, :apply) == []
  end

  test "refuses when the recomputed plan owes no updates", %{calls: calls, script: _script} do
    stub_fleet([
      host_with_updates(%{
        updates: %{
          "upgradable_count" => 0,
          "upgradable_security_count" => 0,
          "package_scan_age_s" => 100,
          "services_need_restart" => [],
          "config_review_pending" => []
        }
      })
    ])

    assert {:error, {:dispatch_refused, {:no_rung, "apply_updates", _rung}}} =
             Dispatcher.apply_updates("server6", ["policykit-1"])

    assert rpc_calls(calls, :apply) == []
  end

  test "a held dpkg lock surfaces as a defer-conditions refusal", %{script: script} do
    stub_fleet([host_with_updates()])
    script_answer(script, Fusebox.HostUpdates, :apply, ["policykit-1"], {:error, :dpkg_locked})

    assert {:error, {:dispatch_refused, {:dpkg_locked, "server6"}}} =
             Dispatcher.apply_updates("server6", ["policykit-1"])
  end

  test "dry run simulates without taking the lease or changing anything", %{
    calls: calls,
    script: script
  } do
    stub_fleet([host_with_updates()])

    script_answer(
      script,
      Fusebox.HostUpdates,
      :simulate,
      ["policykit-1"],
      {:ok,
       [
         %{
           "name" => "policykit-1",
           "from" => "126-2ubuntu0",
           "to" => "126-2ubuntu0.1"
         }
       ]}
    )

    # Park the fleet lease: a dry run must NOT need it, and must not touch it.
    insert_lease("other-dispatch", expires_in: 600)

    assert {:ok, outcome} = Dispatcher.apply_updates("server6", ["policykit-1"], dry_run: true)
    assert outcome =~ "dry run on server6"
    assert outcome =~ "1 package(s) would change"
    assert outcome =~ "policykit-1 126-2ubuntu0 → 126-2ubuntu0.1"

    assert lease_holders() == ["other-dispatch"]

    # Only the simulation was dialled — never the real apply.
    assert rpc_calls(calls, :apply) == []
    assert length(rpc_calls(calls, :simulate)) == 1
  end

  describe "reboot_host (B-1539 slice 4, shadow first)" do
    defp reboot_host(overrides \\ %{}) do
      healthy_host(
        Map.merge(
          %{
            kernel_stale: true,
            updates: %{
              "kernel_running" => "7.0.0-31-generic",
              "kernel_installed" => "7.0.0-34-generic",
              "services_need_restart" => [],
              "package_scan_age_s" => 100
            }
          },
          overrides
        )
      )
    end

    test "a dry run with prerequisites attested reports what it WOULD do and dials nothing", %{
      calls: calls
    } do
      stub_fleet([reboot_host()])

      assert {:ok, outcome} =
               Dispatcher.reboot_host("server6", dry_run: true, prerequisites_attested: true)

      assert outcome =~ "WOULD reboot"
      assert outcome =~ "7.0.0-34"
      assert outcome =~ "nothing was done"
      assert :ets.tab2list(calls) == []
    end

    test "a dry run refuses unattested human prerequisites" do
      stub_fleet([reboot_host()])

      assert {:error, {:human_prerequisites_not_attested, prereqs}} =
               Dispatcher.reboot_host("server6", dry_run: true)

      assert prereqs != []
    end

    test "single-homed downtime must be accepted by name" do
      stub_fleet([reboot_host(%{sole_replica_projects: ["coding_agent"]})])

      assert {:error, {:single_homed_downtime_not_accepted, ["coding_agent"]}} =
               Dispatcher.reboot_host("server6", dry_run: true, prerequisites_attested: true)

      assert {:ok, _} =
               Dispatcher.reboot_host("server6",
                 dry_run: true,
                 prerequisites_attested: true,
                 accept_downtime: ["coding_agent"]
               )
    end

    test "a host that owes no reboot is refused" do
      stub_fleet([healthy_host()])

      assert {:error, {:no_step, "reboot_host", _rung}} =
               Dispatcher.reboot_host("server6", dry_run: true, prerequisites_attested: true)
    end

    test "a blocked plan (stale host fact) is refused" do
      stub_fleet([reboot_host(%{collected_at: DateTime.shift(DateTime.utc_now(), hour: -1)})])

      assert {:error, _} =
               Dispatcher.reboot_host("server6", dry_run: true, prerequisites_attested: true)
    end

    test "a live reboot is refused unless REBOOT_RUNG_MODE is authoritative", %{calls: calls} do
      stub_fleet([reboot_host()])
      assert {:error, :reboot_actuation_disabled} = Dispatcher.reboot_host("server6")
      assert :ets.tab2list(calls) == []
    end

    test "authoritative: schedules via Fusebox.HostReboot under the fleet lease and enqueues verification",
         %{calls: calls, script: script} do
      Application.put_env(:ops_center, :reboot_rung_mode, :authoritative)
      on_exit(fn -> Application.delete_env(:ops_center, :reboot_rung_mode) end)

      stub_fleet([reboot_host()])

      script_answer(
        script,
        Fusebox.HostReboot,
        :schedule,
        :ignored,
        {:ok, %{boot_id: "boot-1", kernel_release: "7.0.0-31-generic", delay_s: 60}}
      )

      test_pid = self()

      assert {:ok, outcome} =
               Dispatcher.reboot_host("server6",
                 prerequisites_attested: true,
                 holder: "proposal:t1",
                 enqueue_verify: fn args -> send(test_pid, {:verify, args}) end
               )

      assert outcome =~ "scheduled"
      assert [{:call, _, Fusebox.HostReboot, :schedule, []}] = rpc_calls(calls, :schedule)

      assert_received {:verify,
                       %{
                         "prior_boot_id" => "boot-1",
                         "expected_kernel" => "7.0.0-34-generic",
                         "holder" => "proposal:t1"
                       }}

      # The lease is HELD after the RPC returns (released only by verification).
      assert %{rows: [["proposal:t1"]]} =
               OpsCenter.Repo.query!("SELECT holder FROM maintenance_leases WHERE name = 'fleet'")
    end

    test "authoritative: the preconditions still refuse (unattested prerequisites)", %{
      calls: calls
    } do
      Application.put_env(:ops_center, :reboot_rung_mode, :authoritative)
      on_exit(fn -> Application.delete_env(:ops_center, :reboot_rung_mode) end)
      stub_fleet([reboot_host()])

      assert {:error, {:human_prerequisites_not_attested, _}} = Dispatcher.reboot_host("server6")
      assert rpc_calls(calls, :schedule) == []
    end

    test "verify_reboot: pending until a NEW boot_id, then verified and the lease released", %{
      script: script
    } do
      OpsCenter.Repo.query!(
        "INSERT INTO maintenance_leases (name, holder, operation, acquired_at, expires_at) VALUES ('fleet', 'proposal:v1', 'reboot_host', now(), now() + interval '1 hour')"
      )

      args = %{
        "server" => "server6-nonexistent",
        "holder" => "proposal:v1",
        "prior_boot_id" => "boot-1",
        "expected_kernel" => "7.0.0-34-generic",
        "scheduled_at" => DateTime.to_iso8601(DateTime.shift(DateTime.utc_now(), minute: -2))
      }

      script_answer(
        script,
        Fusebox.HostReboot,
        :boot_facts,
        :ignored,
        {:ok, %{boot_id: "boot-1", kernel_release: "7.0.0-31-generic"}}
      )

      assert :pending = Dispatcher.verify_reboot(args)

      script_answer(
        script,
        Fusebox.HostReboot,
        :boot_facts,
        :ignored,
        {:ok, %{boot_id: "boot-2", kernel_release: "7.0.0-34-generic"}}
      )

      assert :verified = Dispatcher.verify_reboot(args)

      assert %{rows: []} =
               OpsCenter.Repo.query!("SELECT holder FROM maintenance_leases WHERE name = 'fleet'")
    end

    test "verify_reboot: past the deadline without a new boot_id fails and KEEPS the lease", %{
      script: script
    } do
      OpsCenter.Repo.query!(
        "INSERT INTO maintenance_leases (name, holder, operation, acquired_at, expires_at) VALUES ('fleet', 'proposal:v2', 'reboot_host', now(), now() + interval '1 hour')"
      )

      script_answer(
        script,
        Fusebox.HostReboot,
        :boot_facts,
        :ignored,
        {:ok, %{boot_id: "boot-1", kernel_release: "x"}}
      )

      args = %{
        "server" => "server6",
        "holder" => "proposal:v2",
        "prior_boot_id" => "boot-1",
        "expected_kernel" => nil,
        "scheduled_at" => DateTime.to_iso8601(DateTime.shift(DateTime.utc_now(), hour: -1))
      }

      assert {:failed, :no_new_boot_id} = Dispatcher.verify_reboot(args)

      assert %{rows: [["proposal:v2"]]} =
               OpsCenter.Repo.query!("SELECT holder FROM maintenance_leases WHERE name = 'fleet'")
    end
  end

  describe "B-2556: incident restart (a unit needrestart does NOT owe)" do
    alias OpsCenter.Insight.Situation

    # server6 owes nothing: needrestart lists no units at all.
    defp nothing_owed_host(overrides \\ %{}) do
      healthy_host(
        Map.merge(
          %{updates: %{"services_need_restart" => [], "package_scan_age_s" => 100}},
          overrides
        )
      )
    end

    defp situation!(attrs) do
      now = DateTime.utc_now()

      Situation.create!(
        Map.merge(
          %{
            key: "shared_symptom:#{System.unique_integer([:positive])}",
            status: :open,
            rule: "shared_symptom",
            rules: ["shared_symptom"],
            members: [],
            member_count: 1,
            entities: ["error:nxdomain", "project:third_app", "server:server6"],
            projects: ["third_app"],
            blast_radius: 1,
            evidence: [],
            first_seen_at: now,
            last_seen_at: now,
            score: 40,
            band: "P2",
            scorer_version: 4
          },
          attrs
        ),
        authorize?: false
      )
    end

    defp stub_restart_ok(script) do
      stub_allowed_services(script, ["systemd-resolved", "fail2ban", "fusebox"])
      script_answer(script, Fusebox.Systemd, :action, :restart, :ok)
      script_answer(script, Fusebox.Systemd, :action, :is_active, {:ok, :active})
    end

    test "an open situation naming the unit on this host restarts it (owed or not)", %{
      calls: calls,
      script: script
    } do
      stub_fleet([nothing_owed_host()])
      stub_restart_ok(script)
      s = situation!(%{})

      assert {:ok, outcome} =
               Dispatcher.restart_unit("server6", "systemd-resolved.service", incident: %{"situation_id" => s.id})

      assert outcome =~ "incident restart of systemd-resolved.service on server6"
      assert outcome =~ "situation #{s.id}"

      assert [_] =
               calls
               |> rpc_calls(:action)
               |> Enum.filter(&match?({:call, _, _, _, [:restart, "systemd-resolved"]}, &1))

      # Without the incident link the same restart is the owed path, and refused.
      assert {:error, {:dispatch_refused, {:unit_not_owed, _, []}}} =
               Dispatcher.restart_unit("server6", "systemd-resolved.service")
    end

    test "B-2525: an incident restart of patroni refuses even when the host advertises it", %{
      calls: calls,
      script: script
    } do
      stub_fleet([nothing_owed_host()])
      # The B-2525 sudoers grant makes fusebox advertise patroni.
      stub_allowed_services(script, ["patroni", "systemd-resolved"])
      script_answer(script, Fusebox.Systemd, :action, :restart, :ok)
      s = situation!(%{entities: ["service:patroni", "server:server6"]})

      assert {:error, {:dispatch_refused, reason}} =
               Dispatcher.restart_unit("server6", "patroni.service", incident: %{"situation_id" => s.id})

      assert reason in [
               {:unit_denylisted, "patroni.service"},
               {:unit_never_restarted, "patroni.service", "server6"}
             ]

      assert rpc_calls(calls, :action) == []
    end

    test "a resolved situation, another host or another service refuses as incident_link_stale",
         %{calls: calls, script: script} do
      stub_fleet([nothing_owed_host()])
      stub_restart_ok(script)

      closed = situation!(%{status: :resolved})
      other_host = situation!(%{entities: ["error:nxdomain", "server:server4"]})
      other_service = situation!(%{entities: ["error:enospc", "server:server6"]})

      for {s, why} <- [
            {closed, :closed},
            {other_host, :other_host},
            {other_service, :other_service}
          ] do
        assert {:error, {:dispatch_refused, {:incident_link_stale, {:situation, ^why, _id} = _}}} =
                 s
                 |> restart_incident()
                 |> normalize_stale(),
               "#{why}"
      end

      assert rpc_calls(calls, :action) == []
    end

    test "an open alert naming the unit and host links too; a missing link is refused", %{
      script: script
    } do
      stub_fleet([nothing_owed_host()])
      stub_restart_ok(script)

      {:ok, alert} =
        OpsCenter.Domain.Alert
        |> Ash.Changeset.for_create(:create, %{
          service_name: "fail2ban.service/server6",
          alert_type: :managed_service_down,
          severity: :warning,
          message: "fail2ban is not live on server6",
          metadata: %{"service" => "fail2ban.service", "host" => "server6"}
        })
        |> Ash.create(authorize?: false)

      assert {:ok, _} =
               Dispatcher.restart_unit("server6", "fail2ban.service", incident: %{"alert_id" => alert.id})

      assert {:error, {:dispatch_refused, :incident_link_missing}} =
               Dispatcher.restart_unit("server6", "fail2ban.service", incident: %{})
    end

    test "a denylisted unit is refused even when an incident names it", %{
      calls: calls,
      script: script
    } do
      stub_fleet([nothing_owed_host()])
      stub_restart_ok(script)
      s = situation!(%{entities: ["service:fusebox", "server:server6"]})

      assert {:error, {:dispatch_refused, {:unit_denylisted, "fusebox.service"}}} =
               Dispatcher.restart_unit("server6", "fusebox.service", incident: %{"situation_id" => s.id})

      assert rpc_calls(calls, :action) == []
    end

    test "a blocked plan still refuses", %{script: script} do
      stub_fleet([
        nothing_owed_host(%{collected_at: DateTime.shift(DateTime.utc_now(), day: -1)})
      ])

      stub_restart_ok(script)
      s = situation!(%{})

      assert {:error, {:dispatch_refused, {:plan_blocked, [_ | _]}}} =
               Dispatcher.restart_unit("server6", "systemd-resolved.service", incident: %{"situation_id" => s.id})
    end

    defp restart_incident(s),
      do: Dispatcher.restart_unit("server6", "systemd-resolved.service", incident: %{"situation_id" => s.id})

    # {:situation, :other_host, id, server} / {:situation, :other_service, id, unit} → 3-tuples
    defp normalize_stale({:error, {:dispatch_refused, {:incident_link_stale, {kind, why, id, _}}}}),
      do: {:error, {:dispatch_refused, {:incident_link_stale, {kind, why, id}}}}

    defp normalize_stale(other), do: other
  end
end

defmodule OpsCenter.Maintenance.PlannerTest do
  @moduledoc """
  B-1539 slice 1 — the ordering and precondition engine.

  Every rule here exists because skipping it cost an outage, so each test names
  the one it protects. The planner is pure, which is the point: the matrix below
  runs without a fleet, and the rules can be argued about as data rather than
  discovered during a maintenance window.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Maintenance.Planner

  @now ~U[2026-09-12 12:00:00Z]

  defp host(attrs \\ %{}) do
    Map.merge(
      %{
        server: "server5",
        status: :online,
        class: "compute",
        collected_at: DateTime.shift(@now, second: -30),
        kernel_stale: false,
        reboot_required: false,
        updates: %{"package_scan_age_s" => 600},
        sole_replica_projects: [],
        builds_in_flight: 0,
        runs_patroni: true
      },
      Map.new(attrs)
    )
  end

  defp updates(extra), do: Map.merge(%{"package_scan_age_s" => 600}, extra)

  defp member(name, attrs \\ %{}) do
    Map.merge(
      %{
        "member" => name,
        "host" => name,
        "role" => "replica",
        "state" => "streaming",
        "lag" => 0,
        "leader" => false,
        "nofailover" => false
      },
      attrs
    )
  end

  defp fleet(attrs \\ %{}) do
    Map.merge(
      %{
        now: @now,
        patroni: %{reachable: true, divergent: false, leader_view: true, members: []},
        peers: [
          %{server: "server4", class: "compute", status: :online, healthy?: true},
          %{server: "server5", class: "compute", status: :online, healthy?: true}
        ]
      },
      Map.new(attrs)
    )
  end

  defp blockers(plan), do: Enum.map(plan["blockers"], & &1["blocker"])
  defp cautions(plan), do: Enum.map(plan["cautions"], & &1["caution"])
  defp actions(plan), do: Enum.map(plan["steps"], & &1["action"])

  describe "the ladder — cheapest rung that clears what is pending" do
    test "a host with nothing pending is converged and has no steps" do
      plan = Planner.plan(host(), fleet())

      assert plan["rung"] == "converged"
      assert plan["actionable"] == false
      assert plan["steps"] == []
      assert plan["why"] =~ "Nothing is pending"
    end

    test "units needing a restart is restart_units, NOT a reboot" do
      # server5/6/7 today: fusebox.service maps superseded libraries, kernel is
      # current. The alert says "schedule a drain and bounce" for this; it is one
      # systemctl restart.
      plan =
        Planner.plan(
          host(updates: updates(%{"services_need_restart" => ["fusebox.service"]})),
          fleet()
        )

      assert plan["rung"] == "restart_units"
      assert "restart_units" in actions(plan)
      refute "reboot_host" in actions(plan)
      assert plan["why"] =~ "NOT a reboot"
    end

    test "a stale kernel is reboot_host" do
      plan =
        Planner.plan(
          host(
            kernel_stale: true,
            updates:
              updates(%{
                "kernel_running" => "7.0.0-22-generic",
                "kernel_installed" => "7.0.0-31-generic"
              })
          ),
          fleet()
        )

      assert plan["rung"] == "reboot_host"
      assert plan["why"] =~ "7.0.0-22-generic"
      assert plan["why"] =~ "7.0.0-31-generic"
    end

    test "the distro reboot marker alone is enough, even with a current kernel" do
      # B-1063: kernel comparison and the marker are independent conditions. libc
      # and dbus set the marker without changing the kernel.
      plan =
        Planner.plan(
          host(reboot_required: true, updates: updates(%{"reboot_required_pkgs" => ["libc6"]})),
          fleet()
        )

      assert plan["rung"] == "reboot_host"
      assert plan["why"] =~ "libc6"
    end

    test "a reboot SUBSUMES a unit restart rather than listing both" do
      plan =
        Planner.plan(
          host(
            kernel_stale: true,
            updates: updates(%{"services_need_restart" => ["fusebox.service"]})
          ),
          fleet()
        )

      assert plan["rung"] == "reboot_host"
      assert "reboot_host" in actions(plan)
      refute "restart_units" in actions(plan)
    end

    test "upgradable packages are apply_updates, and security count is carried" do
      plan =
        Planner.plan(
          host(updates: updates(%{"upgradable_count" => 18, "upgradable_security_count" => 0})),
          fleet()
        )

      assert plan["rung"] == "apply_updates"
      assert plan["why"] =~ "18 package(s) upgradable (0 security)"
    end

    test "config awaiting review is surfaced as a HUMAN step, never an agent step" do
      plan =
        Planner.plan(
          host(updates: updates(%{"config_review_pending" => ["/etc/default/grub.ucf-dist"]})),
          fleet()
        )

      assert plan["rung"] == "review_config"
      # It is a prerequisite, not a step the plan performs.
      refute "review_config" in actions(plan)
      prereq = Enum.find(plan["human_prerequisites"], &(&1["action"] == "review_package_config"))
      assert prereq["agent_may_perform"] == false
      assert "/etc/default/grub.ucf-dist" in prereq["files"]

      # And with no machine work to do, there is nothing to verify either — a lone
      # `verify` step would ask an operator to confirm the effect of nothing.
      # (server4 is in exactly this state today.)
      assert plan["steps"] == []
    end
  end

  describe "freshness — I could not ask must fail toward declining" do
    test "a stale host fact BLOCKS the plan" do
      plan =
        Planner.plan(
          host(collected_at: DateTime.shift(@now, hour: -1), kernel_stale: true),
          fleet()
        )

      assert "stale_host_fact" in blockers(plan)
      assert plan["actionable"] == false
      # The rung is still reported, so the caller can see what it WOULD be.
      assert plan["rung"] == "reboot_host"
    end

    test "a missing host fact BLOCKS rather than reading as nothing-to-do" do
      plan = Planner.plan(host(collected_at: nil), fleet())

      assert "no_host_fact" in blockers(plan)
    end

    test "a STALE package scan demotes scan-derived signals to unknown, not to empty" do
      # A scanner that died three weeks ago still ships a parseable file full of
      # numbers that were true then. The counts must not read as "nothing to do".
      plan =
        Planner.plan(
          host(
            updates: %{
              "package_scan_age_s" => 99_999,
              "services_need_restart" => ["fusebox.service"],
              "upgradable_count" => 18,
              "config_review_pending" => ["/etc/x.dpkg-dist"]
            }
          ),
          fleet()
        )

      assert plan["rung"] == "converged"
      assert is_nil(plan["pending"]["services_need_restart"])
      assert is_nil(plan["pending"]["upgradable_count"])
      assert "package_scan_stale" in cautions(plan)
    end

    test "a stale package scan still trusts kernel_stale, which the host reports directly" do
      plan =
        Planner.plan(
          host(kernel_stale: true, updates: %{"package_scan_age_s" => 99_999}),
          fleet()
        )

      assert plan["rung"] == "reboot_host"
      assert "package_scan_stale" in cautions(plan)
      assert plan["blockers"] == []
    end

    test "a host fact with no package_scan_age_s at all is treated as stale" do
      plan =
        Planner.plan(host(updates: %{"services_need_restart" => ["fusebox.service"]}), fleet())

      assert plan["rung"] == "converged"
      assert "package_scan_stale" in cautions(plan)
    end
  end

  describe "Patroni ordering" do
    test "the leader gets a switchover prerequisite naming a valid candidate" do
      f =
        fleet(
          patroni: %{
            reachable: true,
            divergent: false,
            leader_view: true,
            members: [
              member("server5", %{"leader" => true, "role" => "leader"}),
              member("server4")
            ]
          }
        )

      plan = Planner.plan(host(kernel_stale: true), f)

      assert "patroni_leader" in cautions(plan)
      prereq = Enum.find(plan["human_prerequisites"], &(&1["action"] == "patroni_switchover"))
      assert prereq["command"] =~ "--candidate server4"
      assert prereq["agent_may_perform"] == false
      assert plan["blockers"] == []
    end

    test "a nofailover member is NEVER a switchover candidate" do
      # server3 is nofailover by design — B-119, cross-glibc collation hazard.
      f =
        fleet(
          patroni: %{
            reachable: true,
            divergent: false,
            leader_view: true,
            members: [
              member("server5", %{"leader" => true, "role" => "leader"}),
              member("server3", %{"nofailover" => true})
            ]
          }
        )

      plan = Planner.plan(host(kernel_stale: true), f)

      assert "no_switchover_candidate" in blockers(plan)
      assert plan["actionable"] == false
    end

    test "a lagging replica is not a candidate either" do
      f =
        fleet(
          patroni: %{
            reachable: true,
            divergent: false,
            leader_view: true,
            members: [
              member("server5", %{"leader" => true, "role" => "leader"}),
              member("server4", %{"state" => "starting", "lag" => 4_000})
            ]
          }
        )

      plan = Planner.plan(host(kernel_stale: true), f)
      assert "no_switchover_candidate" in blockers(plan)
    end

    test "an unreachable Patroni BLOCKS a disruptive rung — with the REAL empty member list" do
      # REGRESSION. This previously supplied `reachable: false` alongside a
      # NON-EMPTY member list, which is a shape `patroni_view/0` cannot produce:
      # when the cluster cannot be read it returns `members: []`. Membership was
      # derived from that list, so every host read as "not a Patroni host", the
      # cond short-circuited a clause early, and this blocker was dead code in
      # production — a reboot on the leader would have been permitted exactly when
      # we could not tell who the leader was. Found by running the planner against
      # the live fleet, not by the suite.
      f = fleet(patroni: %{reachable: false, divergent: false, leader_view: false, members: []})

      plan = Planner.plan(host(kernel_stale: true, runs_patroni: true), f)
      assert "patroni_unreachable" in blockers(plan)
      refute plan["actionable"]
    end

    test "a host that does NOT run Patroni is unaffected by an unreachable cluster" do
      # A build host must not be blocked by a database it has nothing to do with.
      f = fleet(patroni: %{reachable: false, divergent: false, leader_view: false, members: []})

      plan =
        Planner.plan(
          host(server: "server6", class: "build_hosts", runs_patroni: false, kernel_stale: true),
          f
        )

      assert blockers(plan) == []
      assert plan["actionable"]
    end

    test "divergent Patroni members BLOCK — the raft-partition tell (B-446)" do
      f =
        fleet(
          patroni: %{
            reachable: true,
            divergent: true,
            leader_view: false,
            members: [member("server5"), member("server4")]
          }
        )

      plan = Planner.plan(host(kernel_stale: true), f)
      assert "patroni_divergent" in blockers(plan)
    end

    test "a NON-disruptive rung on the leader is not blocked by Patroni at all" do
      # apply_updates installs without activating; nothing goes down, so the
      # leader question does not arise.
      f =
        fleet(
          patroni: %{
            reachable: true,
            divergent: false,
            leader_view: true,
            members: [
              member("server5", %{"leader" => true}),
              member("server3", %{"nofailover" => true})
            ]
          }
        )

      plan = Planner.plan(host(updates: updates(%{"upgradable_count" => 3})), f)

      assert plan["rung"] == "apply_updates"
      assert plan["blockers"] == []
    end
  end

  describe "hosts without fusebox (2026-10-08, B-1802)" do
    test "owed work on a host that declares no fusebox is planned but not actionable" do
      plan =
        Planner.plan(
          host(server: "server3", class: "db_voters", runs_fusebox: false, kernel_stale: true),
          fleet()
        )

      assert plan["rung"] == "reboot_host"
      refute plan["actionable"]
      assert Enum.any?(plan["blockers"], &(&1["blocker"] == "no_fusebox_executor"))
      assert plan["steps"] != []
    end

    test "B-3043: the blocker names the host type so a wave can pick an executor by kind" do
      plan =
        Planner.plan(
          host(
            server: "vm2",
            class: "project_nodes",
            runs_fusebox: false,
            host_type: :vm,
            kernel_stale: true
          ),
          fleet()
        )

      blocker = Enum.find(plan["blockers"], &(&1["blocker"] == "no_fusebox_executor"))
      assert blocker["host_type"] == "vm"
    end

    test "a fusebox host, or one that declares nothing, is not blocked by it" do
      for runs <- [true, nil] do
        plan = Planner.plan(host(runs_fusebox: runs, kernel_stale: true), fleet())
        refute Enum.any?(plan["blockers"], &(&1["blocker"] == "no_fusebox_executor"))
      end
    end

    test "the nftables prerequisite names the playbook that actually covers the host" do
      [voter] =
        Enum.filter(
          Planner.plan(host(server: "server3", class: "db_voters", kernel_stale: true), fleet())[
            "human_prerequisites"
          ],
          &(&1["action"] == "apply_nftables_role")
        )

      assert voter["command"] =~ "playbooks/sentinel.yml --tags nftables"

      [compute] =
        Enum.filter(
          Planner.plan(host(kernel_stale: true), fleet())["human_prerequisites"],
          &(&1["action"] == "apply_nftables_role")
        )

      assert compute["command"] =~ "playbooks/site.yml --tags nftables"

      [project_node] =
        Enum.filter(
          Planner.plan(
            host(
              server: "vm2",
              class: "project_nodes",
              runs_fusebox: false,
              host_type: :vm,
              kernel_stale: true
            ),
            fleet()
          )["human_prerequisites"],
          &(&1["action"] == "apply_nftables_role")
        )

      assert project_node["command"] =~
               "--limit vm2 playbooks/site.yml --tags project_node_baseline"
    end

    test "a converged host without fusebox carries no such blocker" do
      plan = Planner.plan(host(server: "server3", runs_fusebox: false), fleet())
      assert plan["blockers"] == []
    end
  end

  describe "blast radius" do
    test "a reboot is BLOCKED while the peer compute host is unhealthy" do
      f =
        fleet(
          peers: [
            %{server: "server4", class: "compute", status: :online, healthy?: false},
            %{server: "server5", class: "compute", status: :online, healthy?: true}
          ]
        )

      plan = Planner.plan(host(kernel_stale: true), f)

      assert "compute_peer_unhealthy" in blockers(plan)
      assert plan["actionable"] == false
    end

    test "an unhealthy BUILD host does not block a compute reboot" do
      # The pair rule is about the two hosts that both serve every project.
      f =
        fleet(
          peers: [
            %{server: "server4", class: "compute", status: :online, healthy?: true},
            %{server: "server6", class: "build_hosts", status: :online, healthy?: false}
          ]
        )

      plan = Planner.plan(host(kernel_stale: true), f)
      refute "compute_peer_unhealthy" in blockers(plan)
    end

    test "a db_voter reboot is BLOCKED while another Patroni member is down" do
      f =
        fleet(
          patroni: %{
            reachable: true,
            divergent: false,
            leader_view: true,
            members: [member("server3"), member("server4", %{"state" => "stopped"})]
          }
        )

      plan = Planner.plan(host(server: "server3", class: "db_voters", kernel_stale: true), f)
      assert "patroni_quorum_at_risk" in blockers(plan)
    end

    test "single-homed projects are a stated budget, not a footnote" do
      plan =
        Planner.plan(
          host(kernel_stale: true, sole_replica_projects: ["coding_agent"]),
          fleet()
        )

      caution = Enum.find(plan["cautions"], &(&1["caution"] == "single_homed_services"))
      assert caution["projects"] == ["coding_agent"]
      assert caution["detail"] =~ "~14 minutes"
    end

    test "an in-flight build defers a host rather than queueing behind the reboot" do
      plan = Planner.plan(host(kernel_stale: true, builds_in_flight: 2), fleet())

      caution = Enum.find(plan["cautions"], &(&1["caution"] == "build_in_flight"))
      assert caution["detail"] =~ "dies with it"
    end

    test "single-homed and in-flight-build cautions do NOT fire for a non-disruptive rung" do
      plan =
        Planner.plan(
          host(
            sole_replica_projects: ["coding_agent"],
            builds_in_flight: 2,
            updates: updates(%{"upgradable_count" => 3})
          ),
          fleet()
        )

      refute "single_homed_services" in cautions(plan)
      refute "build_in_flight" in cautions(plan)
    end

    test "a reboot warns about pinned-VM config loss (B-818)" do
      plan = Planner.plan(host(kernel_stale: true), fleet())
      assert "pinned_vm_config_loss" in cautions(plan)
    end

    test "a host that is not :online is blocked, and the drain trap is named" do
      plan = Planner.plan(host(status: :draining, kernel_stale: true), fleet())

      assert "server_not_online" in blockers(plan)
      detail = Enum.find(plan["blockers"], &(&1["blocker"] == "server_not_online"))["detail"]
      assert detail =~ "first secret bootstrap"
    end
  end

  describe "the agent's boundary is surfaced, not hidden" do
    test "a reboot always emits the nftables role as a HUMAN prerequisite" do
      plan = Planner.plan(host(kernel_stale: true), fleet())

      prereq = Enum.find(plan["human_prerequisites"], &(&1["action"] == "apply_nftables_role"))
      assert prereq["agent_may_perform"] == false
      assert prereq["command"] =~ "--tags nftables"
      assert prereq["command"] =~ "--limit server5"
      assert prereq["agent_reason"] =~ "forbidden_action_tools"
    end

    test "a unit restart does NOT demand the nftables role" do
      plan =
        Planner.plan(
          host(updates: updates(%{"services_need_restart" => ["fusebox.service"]})),
          fleet()
        )

      refute Enum.any?(plan["human_prerequisites"], &(&1["action"] == "apply_nftables_role"))
    end

    test "only steps with a dispatch path claim to be implemented (B-1567/B-1571)" do
      plan = Planner.plan(host(kernel_stale: true), fleet())

      assert plan["steps"] != []
      # restart_units (B-1567), apply_updates (B-1571) and — since slice 4b —
      # reboot_host have dispatch paths; verify rides inside them. reboot_host's
      # path is gated by REBOOT_RUNG_MODE, and its note must SAY so: a step
      # claiming a path without naming its gate is how an operator gets told a
      # reboot happened when nothing did.
      for step <- plan["steps"] do
        case step["action"] do
          "reboot_host" ->
            assert step["implemented"] == true
            assert step["implemented_note"] =~ "REBOOT_RUNG_MODE"

          action when action in ["restart_units", "apply_updates", "verify"] ->
            assert step["implemented"] == true

          _unimplemented ->
            assert step["implemented"] == false
            refute step["implemented_note"] in [nil, ""]
        end
      end
    end

    test "every plan ends with a verify step that asks the lowest truth" do
      plan = Planner.plan(host(kernel_stale: true), fleet())

      verify = List.last(plan["steps"])
      assert verify["action"] == "verify"
      assert Enum.any?(verify["checks"], &(&1 =~ "uname -r"))
      assert Enum.any?(verify["checks"], &(&1 =~ "nft list ruleset"))
      assert verify["detail"] =~ "never the ~60s pumped fact"
    end

    test "the restart_units step names the dispatch path and the EXISTING fusebox self-restart transport" do
      # An RPC into fusebox telling it to restart itself looks impossible, and an
      # earlier draft of this note claimed it was. It is not: Fusebox.Systemd
      # routes a self-action through `systemd-run --on-active=2`, so the RPC
      # returns before the BEAM dies — the same path bare-metal fusebox deploys
      # use, already guarded by SelfRestartGuard after the B-097 storm. The note
      # has to say so, or a later slice goes and invents a transport that exists.
      plan =
        Planner.plan(
          host(updates: updates(%{"services_need_restart" => ["fusebox.service"]})),
          fleet()
        )

      step = Enum.find(plan["steps"], &(&1["action"] == "restart_units"))
      assert step["units"] == ["fusebox.service"]
      assert step["implemented"] == true
      assert step["implemented_note"] =~ "restart_host_unit"
      assert step["implemented_note"] =~ "systemd-run --on-active=2"
      assert step["implemented_note"] =~ "SelfRestartGuard"
    end

    test "steps are indexed in order" do
      plan =
        Planner.plan(
          host(kernel_stale: true, updates: updates(%{"upgradable_count" => 5})),
          fleet()
        )

      assert Enum.map(plan["steps"], & &1["index"]) == Enum.to_list(1..length(plan["steps"]))
      assert actions(plan) == ["apply_updates", "reboot_host", "verify"]
    end
  end

  describe "fleet_plan/2 ordering" do
    test "converged hosts are omitted from the queue and listed separately" do
      hosts = [host(server: "server4"), host(server: "server5", kernel_stale: true)]
      out = Planner.fleet_plan(hosts, fleet())

      assert out["order"] == ["server5"]
      assert out["converged"] == ["server4"]
    end

    test "the Patroni leader is ordered LAST" do
      f =
        fleet(
          patroni: %{
            reachable: true,
            divergent: false,
            leader_view: true,
            members: [member("server4", %{"leader" => true}), member("server5")]
          },
          peers: [
            %{server: "server4", class: "compute", status: :online, healthy?: true},
            %{server: "server5", class: "compute", status: :online, healthy?: true}
          ]
        )

      hosts = [
        host(server: "server4", kernel_stale: true),
        host(server: "server5", kernel_stale: true)
      ]

      out = Planner.fleet_plan(hosts, f)
      assert List.last(out["order"]) == "server4"
    end

    test "cheapest rung first among equals" do
      hosts = [
        host(server: "server6", class: "build_hosts", kernel_stale: true),
        host(
          server: "server7",
          class: "build_hosts",
          updates: updates(%{"services_need_restart" => ["fusebox.service"]})
        )
      ]

      out = Planner.fleet_plan(hosts, fleet(peers: []))
      assert out["order"] == ["server7", "server6"]
    end

    test "build hosts come before compute hosts, which are the constrained pair" do
      hosts = [
        host(server: "server5", class: "compute", kernel_stale: true),
        host(server: "server6", class: "build_hosts", kernel_stale: true)
      ]

      out = Planner.fleet_plan(hosts, fleet())
      assert out["order"] == ["server6", "server5"]
    end

    test "blocked hosts are separated out, not queued" do
      f =
        fleet(
          peers: [
            %{server: "server4", class: "compute", status: :online, healthy?: false},
            %{server: "server5", class: "compute", status: :online, healthy?: true}
          ]
        )

      hosts = [
        host(server: "server5", class: "compute", kernel_stale: true),
        host(server: "server6", class: "build_hosts", kernel_stale: true)
      ]

      out = Planner.fleet_plan(hosts, f)

      assert out["order"] == ["server6"]
      assert Enum.map(out["blocked"], & &1["server"]) == ["server5"]
    end

    test "concurrency is 1 and says so" do
      out = Planner.fleet_plan([host(kernel_stale: true)], fleet())

      assert out["concurrency"] == 1
      assert out["concurrency_note"] =~ "One host in maintenance at a time"
    end
  end
end

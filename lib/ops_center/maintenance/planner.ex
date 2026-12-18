defmodule OpsCenter.Maintenance.Planner do
  @moduledoc """
  B-1539 slice 1: the ordering and precondition engine behind
  `plan_host_maintenance` / `plan_fleet_maintenance`.

  ## Why this is a module and not a runbook

  `HostUpdatesPending` (SLO F) DETECTS un-activated updates and cannot fix them.
  Manifest §2.12: a condition a rule can detect but only a human can fix is a
  *reconciliation gap*, not a monitoring feature. The fix is the five-step
  procedure in `infrastructure/runbooks/host-updates-pending.md`, every step of
  which exists because skipping it cost an outage — and it is currently executed
  by a human reading prose under time pressure.

  This turns that prose into an answer a machine can compute and a human (or an
  agent) can read: what rung does this host actually need, in what order, what
  must be true first, and what will go down while it happens.

  ## Read-only, by construction

  The planner plans and does not act. There is no dispatch here, no Fusebox
  call, no systemd, no privilege of any kind — `plan/2` is a pure function
  over observed facts. Execution of an approved `restart_units` step lives in
  `OpsCenter.Maintenance.Dispatcher` (B-1567), reached only through the
  approved-proposal spine — which recomputes THIS plan at dispatch time rather
  than trusting the plan the human approved.

  ## The ladder

  The plan picks the cheapest rung that actually clears what is pending, which is
  usually **not** a reboot:

  | rung            | fires when                                    |
  |-----------------|-----------------------------------------------|
  | `review_config` | `.dpkg-dist` / `.ucf-dist` awaiting review     |
  | `apply_updates` | `upgradable_count > 0`                        |
  | `restart_units` | `services_need_restart` non-empty             |
  | `reboot_host`   | `kernel_stale` or `reboot_required`           |

  A reboot restarts everything, so `restart_units` is dropped when a reboot is
  already in the plan rather than being listed twice. At the time of writing,
  several hosts each need exactly one `systemctl restart fusebox` and NO reboot —
  while the alert that covers them says "schedule a drain and bounce", because
  the rule cannot make that distinction and this can.

  ## "I could not ask" fails toward declining

  Two independent freshness bounds, both lifted from `HostUpdatesPending` so the
  planner and the rule cannot drift apart:

    * the host fact itself (#{300}s — the pump posts every ~60s);
    * `package_scan_age_s` (#{10_800}s — `fleet-package-scan` runs hourly and
      OUT of band, because an `apt` call in the liveness pump can block on the
      dpkg lock).

  A stale host fact BLOCKS the plan outright. A stale package scan does not — it
  demotes the scan-derived signals (`services_need_restart`,
  `config_review_pending`, `upgradable_count`) to unknown while still trusting
  `kernel_stale` / `reboot_required`, which the host reports directly. A scanner
  that died three weeks ago still leaves a perfectly parseable file full of
  numbers that were true then; that is the contract `host-updates-pending.md`
  spells out, and believing it is how a plan recommends nothing on a host that
  needs everything.

  ## Ordering constraints, and the outage each one prevents

    * **Patroni leader last, and only after a switchover.** A reboot on the leader
      forces an unplanned promotion. The switchover step is emitted as part of the
      plan; if no other member is `streaming` with lag 0, the plan is BLOCKED
      rather than ordered — there is nowhere safe to move the leader to.
    * **Never a `nofailover` member as the candidate.** the db voter is tagged
      `nofailover` deliberately (B-119: cross-glibc collation hazard, REINDEX
      before any emergency promotion). It must never be proposed as a switchover
      target.
    * **Never two compute hosts at once.** Both carry every project and DNS
      round-robins between them, so losing both is 100% down, not 50%. A reboot
      is blocked while the peer compute host is not healthy.
    * **db_voters quorum.** the db voter holds a raft vote; taking it down while another
      PG member is already unhealthy risks the quorum, which is the B-446 wedge.
    * **Single-homed services get a stated budget, not a footnote.** `coding_agent`
      (a compute host only) and `example_app_ingest` (a compute host only) go FULLY down for the
      window — ~14 minutes to serving, not the 3-5 a drain-swap suggests.
    * **An in-flight build defers a build host.** It does not queue behind a
      reboot; it dies with it.

  ## What the agent may NOT do, surfaced rather than hidden

  Runbook step 1 is `ansible-playbook --tags nftables`, and `:ansible_apply` sits
  in `Policy.@forbidden_action_tools`. The agent must not gain Ansible. So a plan
  that needs it emits a **human-owned prerequisite**: "here are the steps I can
  take, and here is the one you must take first." A boot-time nftables load
  failure leaves a host with no firewall, no NAT and no cross-server VM
  forwarding while every other unit looks healthy — which is what a compute host booted
  into on 2026-09-03.

  Likewise the plan NEVER contains a drain. `Server.status = :draining` makes the
  heartbeat carry `drain: true`, and a guest that receives it self-drains instead
  of completing its first secret bootstrap; a host left draining across a reboot
  comes back with VMs that boot, idle, and get recycled in a loop. Drain to
  quiesce a host that is STAYING UP. For a reboot, the reboot stops the VMs anyway.
  """

  # Kept identical to OpsCenter.Monitoring.Rules.HostUpdatesPending. If one moves,
  # the other must: a planner that trusts a fact the rule has written off would
  # recommend work against numbers the board has already stopped believing.
  @host_fact_stale_seconds 300
  @scan_stale_seconds 10_800

  @rungs [:review_config, :apply_updates, :restart_units, :reboot_host]

  @doc "Freshness bound for the host fact itself, in seconds."
  def host_fact_stale_seconds, do: @host_fact_stale_seconds

  @doc "Freshness bound for the out-of-band package scan, in seconds."
  def scan_stale_seconds, do: @scan_stale_seconds

  @doc "The ladder, cheapest first."
  def rungs, do: @rungs

  @doc """
  Plan maintenance for ONE host.

  `host` is an observation map (see `OpsCenter.Domain.MaintenancePlan` for the
  live gatherer):

      %{
        server: "server5",
        status: :online,
        class: "compute",
        collected_at: %DateTime{},
        kernel_stale: false,
        reboot_required: false,
        updates: %{"upgradable_count" => 18, ...},
        sole_replica_projects: ["coding_agent"],
        builds_in_flight: 0
      }

  `fleet` carries the cross-host context every ordering rule needs:

      %{
        now: %DateTime{},
        patroni: %{reachable: true, divergent: false, members: [...]},
        peers: [%{server: "server4", class: "compute", status: :online, healthy?: true}, ...]
      }

  Returns a map with `rung`, `steps`, `blockers`, `cautions` and
  `human_prerequisites`. A plan with a non-empty `blockers` list is NOT
  actionable; `rung` is still reported so the caller can see what it WOULD be.
  """
  def plan(host, fleet) do
    now = Map.get(fleet, :now) || DateTime.utc_now()
    fact_age = fact_age_seconds(host, now)
    scan_age = scan_age_seconds(host)
    scan_fresh? = is_integer(scan_age) and scan_age < @scan_stale_seconds

    pending = pending_work(host, scan_fresh?)
    rungs = rungs_for(pending)
    blockers = blockers(host, fleet, fact_age, rungs)
    cautions = cautions(host, fleet, scan_fresh?, scan_age, rungs)

    %{
      "server" => Map.get(host, :server),
      "generated_at" => DateTime.to_iso8601(now),
      "rung" => rung_name(rungs),
      "actionable" => blockers == [] and rungs != [],
      "why" => why(rungs, pending, blockers),
      "observation" => observation(host, fact_age, scan_age, scan_fresh?),
      "pending" => pending,
      "blockers" => blockers,
      "cautions" => cautions,
      "human_prerequisites" => human_prerequisites(host, fleet, rungs),
      "steps" => steps(host, fleet, rungs)
    }
  end

  @doc """
  Order the whole fleet: which hosts need work, and in what sequence.

  The ordering is not a preference list, it is the constraint set applied in
  priority order:

    1. hosts needing nothing are omitted entirely;
    2. hosts whose plan is BLOCKED come last, flagged — they are owed a decision,
       not a slot in the queue;
    3. the Patroni leader goes last among the actionable ones;
    4. compute hosts are serialised against each other (never concurrent);
    5. otherwise cheapest rung first, so a fleet of `restart_units` is cleared
       without anyone scheduling a reboot window.

  `concurrency` is deliberately reported as 1. The fleet-wide bound is one host
  in maintenance at a time, and B-1043 is why it is stated rather than assumed:
  a per-process rate limit is not a fleet bound — both ops_center replicas ran a
  converger and each correctly believed it was within budget, 46 s apart.
  """
  def fleet_plan(hosts, fleet) do
    plans = Enum.map(hosts, &plan(&1, fleet))
    {work, converged} = Enum.split_with(plans, &(&1["rung"] != "converged"))
    {actionable, blocked} = Enum.split_with(work, & &1["actionable"])

    ordered = Enum.sort_by(actionable, &order_key(&1, fleet))

    %{
      "generated_at" => DateTime.to_iso8601(Map.get(fleet, :now) || DateTime.utc_now()),
      "concurrency" => 1,
      "concurrency_note" =>
        "One host in maintenance at a time, fleet-wide. Do not start the next host " <>
          "until the previous one verifies. A halted plan leaves ONE host mid-maintenance " <>
          "and every other host untouched, which is a known state; two halted hosts is not.",
      "order" => Enum.map(ordered, & &1["server"]),
      "plans" => ordered,
      "blocked" => blocked,
      "converged" => Enum.map(converged, & &1["server"])
    }
  end

  # --- the ladder ----------------------------------------------------------

  defp pending_work(host, scan_fresh?) do
    updates = ensure_map(Map.get(host, :updates))

    # kernel_stale / reboot_required come straight from the host fact, so they
    # are trusted even when the hourly package scan is stale. Everything else is
    # scan-derived and becomes `nil` (unknown) rather than a falsy "nothing to do".
    %{
      "kernel_stale" => Map.get(host, :kernel_stale) == true,
      "reboot_required" => Map.get(host, :reboot_required) == true,
      "reboot_required_pkgs" => list(updates, "reboot_required_pkgs"),
      "kernel_running" => Map.get(updates, "kernel_running"),
      "kernel_installed" => Map.get(updates, "kernel_installed"),
      "services_need_restart" => if(scan_fresh?, do: list(updates, "services_need_restart")),
      "config_review_pending" => if(scan_fresh?, do: list(updates, "config_review_pending")),
      "upgradable_count" => if(scan_fresh?, do: Map.get(updates, "upgradable_count")),
      "upgradable_security_count" => if(scan_fresh?, do: Map.get(updates, "upgradable_security_count"))
    }
  end

  defp rungs_for(pending) do
    reboot? = pending["kernel_stale"] or pending["reboot_required"]

    rungs =
      []
      |> maybe_rung(:review_config, (pending["config_review_pending"] || []) != [])
      |> maybe_rung(:apply_updates, (pending["upgradable_count"] || 0) > 0)
      |> maybe_rung(:restart_units, (pending["services_need_restart"] || []) != [])
      |> maybe_rung(:reboot_host, reboot?)

    # A reboot restarts every unit on the host, so listing restart_units beside it
    # is redundant work an operator would reasonably wonder about.
    if :reboot_host in rungs, do: rungs -- [:restart_units], else: rungs
  end

  defp maybe_rung(acc, rung, true), do: acc ++ [rung]
  defp maybe_rung(acc, _rung, _false), do: acc

  defp rung_name([]), do: "converged"
  defp rung_name(rungs), do: rungs |> List.last() |> to_string()

  # --- preconditions -------------------------------------------------------

  defp blockers(host, fleet, fact_age, rungs) do
    server = Map.get(host, :server)

    [
      stale_fact_blocker(fact_age),
      status_blocker(host),
      patroni_blocker(host, fleet, rungs),
      compute_peer_blocker(host, fleet, rungs),
      quorum_blocker(host, fleet, rungs),
      fusebox_blocker(host, rungs)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Map.put(&1, "server", server))
  end

  # 2026-10-08 (B-1802): every executable rung runs through the host's fusebox.
  # the db voter (db_voters) runs none, so once its host fact carried package data the
  # agent planned and dispatched dry runs there every tick — each one failed
  # `Fusebox RPC failed: :nodedown`, and one run misread it as "fusebox on the db voter
  # is down" and proposed restarting a unit that does not exist. A host that
  # declares capabilities WITHOUT fusebox is planned (the owed work stays
  # visible) but never actionable for the agent; a human runs it. A host that
  # declares no capabilities at all (`runs_fusebox: nil`) is not blocked.
  #
  # B-3043: `runs_fusebox` now comes from the declared `Server.host_type`, and
  # the blocker names the type so a consumer (the reboot wave, B-3041) can pick
  # an executor by kind instead of pattern-matching the prose.
  @fusebox_rungs [:apply_updates, :restart_units, :reboot_host]

  defp fusebox_blocker(host, rungs) do
    if Map.get(host, :runs_fusebox) == false and Enum.any?(rungs, &(&1 in @fusebox_rungs)) do
      %{
        "blocker" => "no_fusebox_executor",
        "host_type" => to_string(Map.get(host, :host_type) || "vm"),
        "detail" =>
          "This host runs no fusebox, and every maintenance rung (package apply, unit " <>
            "restart, reboot, the nftables precheck) executes through it. The pending " <>
            "work is listed so it is not forgotten, but only a human can carry it out here."
      }
    end
  end

  defp stale_fact_blocker(nil) do
    %{
      "blocker" => "no_host_fact",
      "detail" =>
        "This host has no usable host fact, so nothing about its package state can " <>
          "be asserted. Planning from an absent observation is how a scanner reports " <>
          "an all-clear it never measured."
    }
  end

  defp stale_fact_blocker(age) when age >= @host_fact_stale_seconds do
    %{
      "blocker" => "stale_host_fact",
      "detail" =>
        "Host fact is #{age}s old (bound #{@host_fact_stale_seconds}s). A host that " <>
          "stopped reporting is HostSilent's problem; acting on a frozen row risks " <>
          "rebooting a host that was already rebooted. Fix the reporting first."
    }
  end

  defp stale_fact_blocker(_age), do: nil

  defp status_blocker(%{status: :online}), do: nil

  defp status_blocker(host) do
    %{
      "blocker" => "server_not_online",
      "detail" =>
        "Server status is #{inspect(Map.get(host, :status))}, not :online. Maintenance " <>
          "assumes a host that is serving normally. Note a host must NOT be left " <>
          ":draining across a reboot — a draining host's guests cannot complete their " <>
          "first secret bootstrap (2026-09-03)."
    }
  end

  defp patroni_blocker(host, fleet, rungs) do
    cond do
      not disruptive?(rungs) ->
        nil

      not patroni_member?(host, fleet) ->
        nil

      not patroni_reachable?(fleet) ->
        %{
          "blocker" => "patroni_unreachable",
          "detail" =>
            "This host runs Patroni and the cluster view could not be read, so whether " <>
              "it holds the leader is unknown. Refusing rather than guessing: a reboot " <>
              "on the leader forces an unplanned promotion."
        }

      patroni_divergent?(fleet) ->
        %{
          "blocker" => "patroni_divergent",
          "detail" =>
            "Patroni members DISAGREE about cluster membership (the raft-partition tell, " <>
              "B-446). Resolve the disagreement before taking any member down — trust " <>
              "patronictl on the leader, not a cached cluster_status."
        }

      leader?(host, fleet) and switchover_candidates(host, fleet) == [] ->
        %{
          "blocker" => "no_switchover_candidate",
          "detail" =>
            "This host holds the Patroni leader and no other member is `streaming` with " <>
              "lag 0 and without the `nofailover` tag. There is nowhere safe to move the " <>
              "leader, so the reboot cannot be ordered. A db voter is nofailover by design " <>
              "(B-119: cross-glibc collation hazard — REINDEX before any emergency promotion)."
        }

      true ->
        nil
    end
  end

  defp compute_peer_blocker(host, fleet, rungs) do
    if disruptive?(rungs) and Map.get(host, :class) == "compute" do
      unhealthy =
        fleet
        |> peers(host)
        |> Enum.filter(&(&1.class == "compute" and not &1.healthy?))

      if unhealthy != [] do
        %{
          "blocker" => "compute_peer_unhealthy",
          "detail" =>
            "Peer compute host(s) #{names(unhealthy)} are not healthy. Both compute hosts " <>
              "carry every project and DNS round-robins between them, so taking this one " <>
              "down while a peer is degraded is 100% down, not 50%. Never two compute hosts " <>
              "at once."
        }
      end
    end
  end

  defp quorum_blocker(host, fleet, rungs) do
    if disruptive?(rungs) and Map.get(host, :class) == "db_voters" do
      unhealthy =
        fleet
        |> patroni_members()
        |> Enum.filter(&(&1["state"] not in ["running", "streaming"]))

      if unhealthy != [] do
        %{
          "blocker" => "patroni_quorum_at_risk",
          "detail" =>
            "This host is a raft voter and #{length(unhealthy)} other Patroni member(s) " <>
              "are not running/streaming. Taking the voter down now risks the quorum — " <>
              "a Patroni raft wedge presents as a deploy-time ENOSPC and cluster_status " <>
              "will not tell you the truth about it (B-446)."
        }
      end
    end
  end

  # --- cautions (do not block, but change the budget) ----------------------

  defp cautions(host, fleet, scan_fresh?, scan_age, rungs) do
    Enum.reject(
      [
        scan_caution(scan_fresh?, scan_age),
        sole_replica_caution(host, rungs),
        build_caution(host, rungs),
        leader_caution(host, fleet, rungs),
        pinned_vm_caution(rungs)
      ],
      &is_nil/1
    )
  end

  defp scan_caution(true, _age), do: nil

  defp scan_caution(_false, age) do
    detail =
      case age do
        nil -> "The host fact carries no `package_scan_age_s` at all"
        n -> "The package scan is #{n}s old (bound #{@scan_stale_seconds}s)"
      end

    %{
      "caution" => "package_scan_stale",
      "detail" =>
        detail <>
          ", so services_need_restart, config_review_pending and upgradable_count are " <>
          "reported as UNKNOWN rather than empty. kernel_stale and reboot_required come " <>
          "straight from the host and are still trusted. Fix `fleet-package-scan.timer` " <>
          "before believing any count here."
    }
  end

  defp sole_replica_caution(host, rungs) do
    projects = Map.get(host, :sole_replica_projects) || []

    if disruptive?(rungs) and projects != [] do
      %{
        "caution" => "single_homed_services",
        "projects" => projects,
        "detail" =>
          "#{Enum.join(projects, ", ")} run ONLY on this host and go fully down for the " <>
            "window — budget ~14 minutes to serving, not the 3-5 a drain-swap suggests. " <>
            "This is an outage to schedule, not a rolling restart."
      }
    end
  end

  defp build_caution(host, rungs) do
    n = Map.get(host, :builds_in_flight) || 0

    if disruptive?(rungs) and n > 0 do
      %{
        "caution" => "build_in_flight",
        "detail" =>
          "#{n} build(s) are in flight on this host. A build does not queue behind a " <>
            "reboot, it dies with it. Defer until they finish, or expect to re-run them."
      }
    end
  end

  defp leader_caution(host, fleet, rungs) do
    if disruptive?(rungs) and leader?(host, fleet) do
      %{
        "caution" => "patroni_leader",
        "candidates" => Enum.map(switchover_candidates(host, fleet), & &1["member"]),
        "detail" =>
          "This host currently holds the Patroni leader. The plan switches it away first — " <>
            "a planned switchover beats letting the reboot force an unplanned promotion."
      }
    end
  end

  defp pinned_vm_caution(rungs) do
    if :reboot_host in rungs do
      %{
        "caution" => "pinned_vm_config_loss",
        "detail" =>
          "A pinned VM's rootfs is recreated on start, so config and certs written into " <>
            "it do not survive the reboot (B-818). Re-run the config play afterwards; the " <>
            "ManagedService row's `recovery` field names the exact play."
      }
    end
  end

  # --- steps ---------------------------------------------------------------

  # A db_voters host (the db voter) gets its minimal sentinel ruleset from
  # sentinel.yml. site.yml applies the same ruleset now (its db_voters nftables
  # play), but sentinel.yml stays the voter's narrow, lockout-reviewed path. The
  # old hint ran site.yml for every host back when site.yml had no voter play,
  # so on the db voter it matched nothing and reported success while checking
  # nothing (found 2026-10-08, before its reboot).
  #
  # A project node (vm2) is the same trap a third time: its inbound firewall is
  # the `project_node_baseline` role in site.yml's project_nodes play, so
  # `--tags nftables` there also matches no play (found 2026-11-25, before vm2's
  # reboot).
  defp nftables_command(host, server) do
    {playbook, tag} =
      case Map.get(host, :class) do
        "db_voters" -> {"playbooks/sentinel.yml", "nftables"}
        "project_nodes" -> {"playbooks/site.yml", "project_node_baseline"}
        _ -> {"playbooks/site.yml", "nftables"}
      end

    "ansible-playbook -i inventories/production/hosts.yml --limit #{server} " <>
      "#{playbook} --tags #{tag}"
  end

  defp human_prerequisites(host, fleet, rungs) do
    server = Map.get(host, :server)

    prereqs =
      if :reboot_host in rungs do
        [
          %{
            "owner" => "human",
            "action" => "apply_nftables_role",
            "command" => nftables_command(host, server),
            "why" =>
              "A boot-time nftables load failure leaves the host with no firewall, no NAT " <>
                "and no cross-server VM forwarding, while every other unit looks healthy. " <>
                "A host has booted into exactly that before. Landing the role BEFORE " <>
                "the reboot is the difference between a clean boot and a silent one.",
            "agent_may_perform" => false,
            "agent_reason" =>
              "`ansible_apply` is in Policy.@forbidden_action_tools. The agent must not " <>
                "gain Ansible, so this step is surfaced rather than silently skipped."
          }
        ]
      else
        []
      end

    prereqs ++ config_review_prereq(host, rungs) ++ leader_prereq(host, fleet, rungs)
  end

  defp config_review_prereq(host, rungs) do
    if :review_config in rungs do
      files = list(ensure_map(Map.get(host, :updates)), "config_review_pending")

      [
        %{
          "owner" => "human",
          "action" => "review_package_config",
          "files" => files,
          "command" => "diff -u /etc/<file>{,.dpkg-dist}",
          "why" =>
            "A package shipped a new conffile and dpkg kept ours. Fold anything wanted " <>
              "into the role in this repo so it stays reproducible, re-run the role, THEN " <>
              "delete the .dpkg-dist. Editing the live file and leaving the repo behind is " <>
              "how the Falco ruleset drifted across three of four hosts (B-851).",
          "agent_may_perform" => false,
          "agent_reason" => "Reviewing a config diff is a judgement call, not a bounded action."
        }
      ]
    else
      []
    end
  end

  defp leader_prereq(host, fleet, rungs) do
    if disruptive?(rungs) and leader?(host, fleet) do
      candidate = host |> switchover_candidates(fleet) |> List.first()

      [
        %{
          "owner" => "human",
          "action" => "patroni_switchover",
          "command" =>
            "patronictl -c /etc/patroni/patroni.yml switchover --leader #{Map.get(host, :server)}" <>
              " --candidate #{candidate && candidate["member"]} --force",
          "why" =>
            "A planned switchover beats letting the reboot force an unplanned promotion. " <>
              "Confirm the candidate is `streaming` with lag 0 and an active replication " <>
              "slot first, and never pick a member tagged `nofailover` (a db voter).",
          "agent_may_perform" => false,
          "agent_reason" =>
            "Patroni is single-writer by design — Convergers.PatroniMember owns it, under a " <>
              "much narrower condition. Two writers driving failover is the race §4 forbids. " <>
              "Never issue it as an ad-hoc agent action: a reboot wave (`start_reboot_wave`, " <>
              "B-3045) performs it in code, verified, with PatroniMember standing down."
        }
      ]
    else
      []
    end
  end

  # A converged host gets NO steps, not even a verify. There is nothing to verify
  # the effect of, and an empty plan that still lists a step reads as work owed.
  defp steps(_host, _fleet, []), do: []

  defp steps(host, fleet, rungs) do
    server = Map.get(host, :server)
    updates = ensure_map(Map.get(host, :updates))

    # `review_config` is a human prerequisite, not something the plan performs, so
    # it is stripped here. A host whose ONLY pending work is a config review
    # therefore has no machine steps at all — and must not be handed a lone
    # `verify` step, which would ask an operator to verify the effect of nothing.
    case Enum.reject(rungs, &(&1 == :review_config)) do
      [] ->
        []

      machine_rungs ->
        machine_rungs
        |> Enum.map(&step(&1, server, updates))
        |> then(fn steps -> steps ++ [verify_step(server, rungs, fleet, host)] end)
        |> Enum.with_index(1)
        |> Enum.map(fn {step, i} -> Map.put(step, "index", i) end)
    end
  end

  defp step(:apply_updates, server, updates) do
    %{
      "action" => "apply_updates",
      "server" => server,
      "detail" =>
        "#{Map.get(updates, "upgradable_count")} upgradable package(s), " <>
          "#{Map.get(updates, "upgradable_security_count") || 0} of them security.",
      "verify" => "apt-get -s upgrade | tail -1   # expect 0 upgraded",
      "implemented" => true,
      "implemented_note" =>
        "B-1571. Executable through the proposal spine: create_action_proposal with " <>
          "tool_name `apply_host_updates` and tool_args {server, packages: [...]} — an " <>
          "EXPLICIT list of name or name=version specs (a host_vulnerable alert's " <>
          "fixed_version maps to a pin); there is no blanket-upgrade path. Fusebox " <>
          "runs `apt-get install --only-upgrade` (upgrades only, never installs), " <>
          "takes a `@pre-apt-<tag>` ZFS snapshot of the root + boot datasets BEFORE " <>
          "apt runs (aborting the step if the snapshot fails) as the rollback anchor " <>
          "— boot-time clone-and-boot revert, never a live zfs rollback of / — and " <>
          "fails closed as :dpkg_locked when the package-manager lock is held. " <>
          "Same dispatch fences as restart_units: recomputed plan, fleet-wide lease. " <>
          "A `dry_run: true` arg runs only `apt-get -s` and reports what WOULD change."
    }
  end

  defp step(:restart_units, server, updates) do
    units = list(updates, "services_need_restart")

    %{
      "action" => "restart_units",
      "server" => server,
      "units" => units,
      "detail" =>
        "#{length(units)} unit(s) still mapping superseded libraries: " <>
          "#{Enum.join(units, ", ")}. These need a RESTART, not a reboot — most library " <>
          "upgrades set no reboot-required marker at all.",
      "verify" => "needrestart -b -r l   # expect the unit absent",
      "implemented" => true,
      "implemented_note" =>
        "B-1567. Executable through the proposal spine: create_action_proposal with " <>
          "tool_name `restart_host_unit` and tool_args {server, unit} — one unit per " <>
          "proposal. At dispatch the plan is RECOMPUTED from live facts (a stale or " <>
          "blocked plan refuses), the unit must still be owed AND advertised by the " <>
          "host's own Fusebox.Systemd.allowed_services (asked, never mirrored — " <>
          "B-850/B-1049), and the fleet-wide maintenance lease must be free. " <>
          "`fusebox.service` rides the self-action path (`schedule_self_action/2` — " <>
          "`sudo systemd-run --on-active=2 systemctl restart fusebox`, so the RPC " <>
          "returns before the BEAM dies — guarded by SelfRestartGuard, 90s " <>
          "single-flight plus a circuit break at 5 restarts/10min); the dispatcher's " <>
          "verify tolerates the node dropping. Units no host advertises (e.g. " <>
          "patroni.service — sudoers deliberately grants no restart, a blind restart " <>
          "on the leader forces failover) cannot be reached through this path at all."
    }
  end

  defp step(:reboot_host, server, updates) do
    %{
      "action" => "reboot_host",
      "server" => server,
      "detail" =>
        "Running #{Map.get(updates, "kernel_running") || "?"}, installed " <>
          "#{Map.get(updates, "kernel_installed") || "?"}.",
      "verify" => "uname -r   # expect the NEW kernel",
      "implemented" => true,
      "implemented_note" =>
        "An approved `reboot_host` proposal (`server`, `prerequisites_attested: true`, " <>
          "`accept_downtime: [slugs]` for single-homed projects) recomputes this plan and " <>
          "checks every precondition (never the Patroni leader). `dry_run: true` stops there. " <>
          "A live reboot additionally needs REBOOT_RUNG_MODE=authoritative on ops_center: " <>
          "Fusebox.HostReboot schedules `systemctl reboot` 60 s out under the fleet lease, and " <>
          "RebootVerify releases the lease only on a NEW boot_id with the host's replicas back."
    }
  end

  defp verify_step(server, rungs, fleet, host) do
    checks =
      if :reboot_host in rungs do
        [
          "uname -r                                   # the NEW kernel",
          "systemctl list-units --state=failed --no-legend   # expect EMPTY",
          "nft list ruleset | wc -l                   # non-trivial; a failed nftables means no firewall",
          "zpool status -x                            # 'all pools are healthy'",
          "fusebox-ctl list                           # VMs re-adopted"
        ] ++ patroni_check(host, fleet)
      else
        [
          "systemctl is-active <unit>                 # ask systemd directly",
          "needrestart -b -r l                        # expect the unit absent"
        ]
      end

    %{
      "action" => "verify",
      "server" => server,
      "checks" => checks,
      "detail" =>
        "Ask the lowest truth directly, never the ~60s pumped fact — a fact-based verify " <>
          "reads the PRE-change state and reports a working change as failed. Halt the " <>
          "whole campaign on the first failed check: one host mid-maintenance is a known " <>
          "state, two is not. (Omitting the verify step is what 503'd app.example.com on " <>
          "2026-07-15.)",
      "implemented" => true,
      "implemented_note" =>
        "The is-active half runs automatically inside every restart_host_unit " <>
          "dispatch (B-1567) — systemd is asked directly after the restart, never the " <>
          "pumped fact. The needrestart sweep remains a human/campaign check between " <>
          "hosts."
    }
  end

  defp patroni_check(host, fleet) do
    if patroni_member?(host, fleet) do
      ["patronictl -c /etc/patroni/patroni.yml list   # replica back to streaming, lag 0"]
    else
      []
    end
  end

  # --- narrative -----------------------------------------------------------

  defp why([], _pending, _blockers),
    do: "Nothing is pending on this host: no stale kernel, no reboot marker, no units owed a restart."

  defp why(rungs, pending, blockers) do
    base = Enum.map_join(rungs, "; ", &rung_reason(&1, pending))

    if blockers == [] do
      base <> "."
    else
      base <>
        " — but the plan is BLOCKED: " <> Enum.map_join(blockers, "; ", & &1["blocker"]) <> "."
    end
  end

  defp rung_reason(:review_config, p), do: "#{length(p["config_review_pending"] || [])} config file(s) await review"

  defp rung_reason(:apply_updates, p) do
    sec = p["upgradable_security_count"] || 0
    "#{p["upgradable_count"]} package(s) upgradable (#{sec} security)"
  end

  defp rung_reason(:restart_units, p),
    do: "#{length(p["services_need_restart"] || [])} unit(s) need a restart, NOT a reboot"

  defp rung_reason(:reboot_host, p) do
    cond do
      p["kernel_stale"] ->
        "kernel #{p["kernel_running"]} is running while #{p["kernel_installed"]} is installed"

      p["reboot_required_pkgs"] != [] ->
        "reboot required by #{Enum.join(p["reboot_required_pkgs"], ", ")}"

      true ->
        "the distro reboot-required marker is set"
    end
  end

  defp observation(host, fact_age, scan_age, scan_fresh?) do
    %{
      "host_fact_age_s" => fact_age,
      "host_fact_fresh" => is_integer(fact_age) and fact_age < @host_fact_stale_seconds,
      "package_scan_age_s" => scan_age,
      "package_scan_fresh" => scan_fresh?,
      "class" => Map.get(host, :class),
      "status" => host |> Map.get(:status) |> to_string()
    }
  end

  # --- ordering ------------------------------------------------------------

  # Sort key, most significant first: the Patroni leader last, then compute hosts
  # after the rest (they are the pair that must never overlap, so they are the
  # ones worth doing when the queue is shortest), then cheapest rung first, then
  # name for a stable order.
  defp order_key(plan, fleet) do
    server = plan["server"]
    leader? = Enum.any?(patroni_members(fleet), &(&1["leader"] and member_host?(&1, server)))
    compute? = get_in(plan, ["observation", "class"]) == "compute"
    rung_rank = Enum.find_index(@rungs, &(to_string(&1) == plan["rung"])) || 99

    {if(leader?, do: 1, else: 0), if(compute?, do: 1, else: 0), rung_rank, server}
  end

  # --- shared predicates ---------------------------------------------------

  # A rung that interrupts service. `review_config` reads a diff and
  # `apply_updates` installs without activating, so neither takes anything down;
  # a restart or a reboot does, and that is what every ordering rule keys on.
  defp disruptive?(rungs), do: :restart_units in rungs or :reboot_host in rungs

  defp patroni_members(fleet), do: get_in(fleet, [:patroni, :members]) || []

  defp patroni_reachable?(fleet), do: get_in(fleet, [:patroni, :reachable]) == true

  defp patroni_divergent?(fleet), do: get_in(fleet, [:patroni, :divergent]) == true

  # B-1539: membership must come from a source that SURVIVES Patroni being down.
  #
  # This used to be derived purely from the live member list, and that made the
  # `patroni_unreachable` blocker dead code in production: `patroni_view/0`
  # returns `members: []` when the cluster cannot be read, so every host then read
  # as "not a Patroni host", the cond short-circuited one clause early, and a
  # reboot on the leader would have been allowed precisely when we could not tell
  # who the leader was. Fail-open, on the safety check written to fail closed.
  #
  # The unit test missed it by supplying `reachable: false` alongside a non-empty
  # member list — self-consistent, and a shape the real gatherer cannot produce.
  # `runs_patroni` comes from the server's declared capabilities instead, which
  # are still true when the REST API is not answering.
  defp patroni_member?(host, fleet) do
    Map.get(host, :runs_patroni) == true or
      Enum.any?(patroni_members(fleet), &member_host?(&1, Map.get(host, :server)))
  end

  defp leader?(host, fleet) do
    Enum.any?(
      patroni_members(fleet),
      &(&1["leader"] and member_host?(&1, Map.get(host, :server)))
    )
  end

  # Patroni names a member by its own `name` (usually the hostname) and separately
  # carries `host` (the IP). Match on either so a fleet that renames one without
  # the other does not silently stop recognising its own leader.
  defp member_host?(member, server) when is_binary(server) do
    member["member"] == server or member["host"] == server or
      String.starts_with?(to_string(member["member"] || ""), server)
  end

  defp member_host?(_member, _server), do: false

  defp switchover_candidates(host, fleet) do
    server = Map.get(host, :server)

    fleet
    |> patroni_members()
    |> Enum.reject(&member_host?(&1, server))
    |> Enum.filter(fn m ->
      m["state"] in ["running", "streaming"] and m["nofailover"] != true and
        (m["lag"] in [0, nil] or m["lag"] == 0)
    end)
  end

  defp peers(fleet, host) do
    server = Map.get(host, :server)
    Enum.reject(Map.get(fleet, :peers) || [], &(&1.server == server))
  end

  defp names(list), do: Enum.map_join(list, ", ", & &1.server)

  defp fact_age_seconds(host, now) do
    case Map.get(host, :collected_at) do
      %DateTime{} = ts -> DateTime.diff(now, ts, :second)
      _ -> nil
    end
  end

  defp scan_age_seconds(host) do
    case host |> Map.get(:updates) |> ensure_map() |> Map.get("package_scan_age_s") do
      n when is_integer(n) -> n
      _ -> nil
    end
  end

  defp list(map, key) do
    case Map.get(map, key) do
      l when is_list(l) -> l
      _ -> []
    end
  end

  defp ensure_map(m) when is_map(m), do: m
  defp ensure_map(_), do: %{}
end

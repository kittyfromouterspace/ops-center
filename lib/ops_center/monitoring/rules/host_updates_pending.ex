defmodule OpsCenter.Monitoring.Rules.HostUpdatesPending do
  @moduledoc """
  B-1063: **a host has installed updates it has not activated** — it needs a bounce.

  ## Why this exists

  `unattended-upgrades` installs packages. Nothing on this fleet ever reboots a
  host. So "patched" and "running the patch" drift apart silently, without
  bound, and until now nothing measured the gap.

  On 2026-09-03 a compute host wedged for 3.5 hours: a kernel Oops in the swap-cgroup
  teardown path (`lookup_swap_cgroup_id`, immediately followed by `BUG:
  scheduling while atomic`) left mm locks permanently held, and the box
  accumulated D-state tasks until load hit 351 at 12% CPU with sshd unable to
  complete a single session. It had been running `7.0.0-22-generic` for **83
  days** with `7.0.0-30-generic` sitting in `/boot` the whole time. The hardware
  reset that recovered it was, incidentally, also the kernel upgrade.

  The part that makes this a rule rather than a post-mortem note: at that
  moment every other host was behind too — a compute host and a build host on the identical
  `-22`, a build host on `-28`, the db voter on `-15`, with a compute host (the PostgreSQL
  leader) and a build host both at 100% swap occupancy, which is the precise
  condition that exercises the faulting path. The fleet was not one unlucky box;
  it was five loaded guns, and the only reason anyone found out is that one of
  them went off.

  ## Tier: notify, deliberately

  This is never a page. Nothing is broken at the moment it fires — the host is
  serving normally, and the correct response is to *schedule* a drain and bounce,
  not to wake someone. It stays active until the host is actually rebooted, which
  is the point: it is a standing "owed work" row, not an event.

  ## Detection

  Two independent conditions from the `updates` host fact, either of which fires:

    * `kernel_stale` — the running kernel differs from the newest installed one.
      This is the specific signal, and the one that was actually true here. It
      holds even when the distro's marker file was never written or has been
      cleaned up.
    * `reboot_required` — `/var/run/reboot-required`, the distro's own marker,
      set by any package needing a restart. Broader, catches non-kernel cases
      (libc, dbus) that a kernel comparison misses.

  Both are reported by the host itself (`Fusebox.HostFacts`), and both are
  **nullable**: `nil` means the host could not determine it, or is running a
  fusebox too old to report the section. `nil` is never treated as "fine" — it
  simply does not fire, because inventing an all-clear from missing data is the
  B-147 mistake.

  ## Stale facts are skipped

  A host that has stopped reporting is `HostSilent`'s problem, not this rule's.
  Judging a frozen row would mean this alert lingers on a host that may well
  have been rebooted already.

  ## Scope

  Per server. `scope_key` is the server name, so each host carries its own row
  and rebooting one resolves only its own.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Monitoring.Finding

  require Logger

  # B-3219: units needrestart asks to restart that Fusebox does NOT advertise
  # (its allowed-services list is a permission fence, not an omission). They
  # become effective at the next boot; declaring them here keeps the always-amber
  # alert honest without widening the agent's restart primitive.
  @reboot_only_units ~w(dbus polkit networkd-dispatcher unattended-upgrades)

  defp reboot_only?(unit) do
    unit |> to_string() |> String.replace_suffix(".service", "") |> Kernel.in(@reboot_only_units)
  end

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :agent,
      action: :reboot_host,
      note:
        "Maintenance.RebootCampaign (REBOOT_CAMPAIGN_MODE) raises it one host at a time in fleet " <>
          "order: nftables prerequisite checked (nft -c + no drift alert), dry run first, then the " <>
          "real reboot — approved by a human in `propose` mode. The Patroni leader's switchover " <>
          "stays human (agent_may_perform: false); a live reboot needs REBOOT_RUNG_MODE=authoritative."
    }

  # Same bound the other host-fact rules use: the pump posts every ~60s, so a
  # row older than this is a reporting problem rather than a package problem.
  @stale_threshold_seconds 300

  # B-1071: the out-of-band scan (`fleet-package-scan`, hourly) is the source of
  # `services_need_restart` and `config_review_pending`. It runs on its own timer,
  # so its numbers can be much older than the host fact carrying them — a scanner
  # that died last week still ships a perfectly parseable file. Anything past this
  # is treated as "cannot tell", never as "nothing to do".
  @scan_stale_threshold_seconds 10_800

  @impl true
  def runbook_path, do: "host-updates-pending.md"

  @impl true
  def route, do: :notify

  @impl true
  def slo_id, do: "F"

  # M12: one observed week before it notifies. Every host on the fleet is behind
  # on the day this ships, so it will fire broadly on first graduation — that is
  # correct, and the shadow week is to confirm it CLEARS on reboot rather than
  # to soften the finding.
  @impl true
  def shadow_until, do: ~U[2026-09-10 00:00:00Z]

  @impl true
  def remediation_hint do
    "Schedule a bounce for this host — it is running older code than it has " <>
      "installed. Order matters: apply the `nftables` role first (a boot-time " <>
      "ruleset-load failure leaves the host with no firewall and no masquerade), " <>
      "switch the Patroni leader away if this host holds it, then reboot. Do NOT " <>
      "leave the server `:draining` across the reboot — a draining host's guests " <>
      "cannot complete their first secret bootstrap. See host-updates-pending.md."
  end

  @impl true
  def evaluate do
    case safe_read(HostFact) do
      {:ok, facts} -> findings(facts)
      _ -> []
    end
  end

  @doc """
  Pure core: one finding per host that is behind. `facts` is the `HostFact`
  list. Public so the matrix is testable without a fleet.
  """
  def findings(facts, now \\ DateTime.utc_now()) do
    facts
    |> Enum.filter(&fresh?(&1, now))
    |> Enum.flat_map(&finding_for/1)
  end

  defp finding_for(fact) do
    kernel_stale? = Map.get(fact, :kernel_stale) == true
    reboot_required? = Map.get(fact, :reboot_required) == true
    updates = fact |> Map.get(:updates) |> ensure_map()

    # B-1071: only trust the scan-derived lists while the scan itself is fresh.
    scan_fresh? =
      case Map.get(updates, "package_scan_age_s") do
        age when is_integer(age) -> age < @scan_stale_threshold_seconds
        _ -> false
      end

    restarts = if scan_fresh?, do: list(updates, "services_need_restart"), else: []
    review = if scan_fresh?, do: list(updates, "config_review_pending"), else: []

    # B-3219: needrestart asks for restarts of units Fusebox deliberately does
    # not advertise (bus/distro plumbing and unattended-upgrades). They cannot
    # be driven by UnitRestartCampaign, so leaving them in the actionable list
    # made this alert stay amber forever. Declare them as deferred to the next
    # reboot instead, and only warn when something actionable remains.
    {deferred, actionable} = Enum.split_with(restarts, &reboot_only?/1)
    reboot_owed? = kernel_stale? or reboot_required?
    deferred_only? = not reboot_owed? and actionable == [] and deferred != []

    if kernel_stale? or reboot_required? or restarts != [] or review != [] do
      [
        %Finding{
          rule_module: __MODULE__,
          scope_key: Map.get(fact, :server_name),
          severity: if(deferred_only?, do: :info, else: :warning),
          message: message(fact, updates, kernel_stale?, reboot_required?, restarts, review),
          metadata:
            Map.merge(
              %{
                "server" => Map.get(fact, :server_name),
                "kernel_stale" => Map.get(fact, :kernel_stale),
                "reboot_required" => Map.get(fact, :reboot_required),
                "kernel_running" => Map.get(updates, "kernel_running"),
                "kernel_installed" => Map.get(updates, "kernel_installed"),
                "reboot_required_pkgs" => Map.get(updates, "reboot_required_pkgs", []),
                "services_need_restart" => if(deferred_only?, do: [], else: actionable),
                "deferred_to_reboot" => deferred,
                "remediation_hint" => hint_for(reboot_owed?, actionable, deferred, deferred_only?),
                "config_review_pending" => review,
                "upgradable_count" => Map.get(updates, "upgradable_count"),
                "upgradable_security_count" => Map.get(updates, "upgradable_security_count"),
                "needrestart_available" => Map.get(updates, "needrestart_available"),
                "package_scan_age_s" => Map.get(updates, "package_scan_age_s")
              },
              if(deferred_only?,
                do: %{
                  "remediation" => %{
                    "owner" => "human",
                    "action" => nil,
                    "note" =>
                      "Only units Fusebox does not advertise are owed a restart; " <>
                        "they take effect at the next reboot. No restart primitive can drive them."
                  }
                },
                else: restart_only_remediation(reboot_owed?, actionable)
              )
            )
          # B-1071
        }
      ]
    else
      []
    end
  end

  # B-1816: the declared remediation is `reboot_host` for every case, but a host
  # that only owes unit restarts (a compute host, 2026-10-08: two tunnel units, kernel
  # current) needs `restart_host_unit` — raised by UnitRestartCampaign, one unit
  # at a time. A reboot owed anywhere keeps the rule default (a reboot restarts
  # everything, so the planner drops restart_units then).
  @doc false
  def restart_only_remediation(reboot_owed?, restarts)

  def restart_only_remediation(false, [_ | _]) do
    %{
      "remediation" => %{
        "owner" => "agent",
        "action" => "restart_host_unit",
        "note" =>
          "Restart-only: no reboot owed. Maintenance.UnitRestartCampaign " <>
            "(UNIT_RESTART_CAMPAIGN_MODE) raises one restart_host_unit proposal per owed unit " <>
            "the host's fusebox advertises; units it will not drive (patroni) become a finding."
      }
    }
  end

  def restart_only_remediation(_reboot_owed?, _restarts), do: %{}

  # B-3219: the hint must follow the same branch as the remediation metadata.
  # Before this, a restart-only host got a "schedule a bounce … reboot" hint
  # alongside metadata saying `restart_host_unit` — two contradictory orders
  # in one payload.
  defp hint_for(false, [_ | _], _deferred, false) do
    "No reboot is owed: run UnitRestartCampaign to restart the listed units one " <>
      "host at a time with `restart_host_unit`, then verify `systemctl is-active`. " <>
      "See host-updates-pending.md."
  end

  defp hint_for(false, [], [_ | _], true) do
    "Only units Fusebox does not advertise are owed a restart; they take effect " <>
      "at the next reboot. This is an info-level reminder, not actionable work. " <>
      "See host-updates-pending.md."
  end

  defp hint_for(_, _, _, _), do: remediation_hint()

  defp list(updates, key) do
    case Map.get(updates, key) do
      l when is_list(l) -> l
      _ -> []
    end
  end

  defp message(fact, updates, kernel_stale?, reboot_required?, restarts, review) do
    host = Map.get(fact, :server_name)
    running = Map.get(updates, "kernel_running")
    installed = Map.get(updates, "kernel_installed")
    pkgs = Map.get(updates, "reboot_required_pkgs", [])

    kernel_part =
      if kernel_stale? and is_binary(running) and is_binary(installed) do
        "running kernel #{running} but #{installed} is installed"
      else
        if kernel_stale?, do: "running an older kernel than the one installed"
      end

    marker_part =
      cond do
        not reboot_required? -> nil
        pkgs == [] -> "the distro reboot-required marker is set"
        true -> "reboot required by #{Enum.join(Enum.take(pkgs, 5), ", ")}"
      end

    # B-1071: the case `/var/run/reboot-required` cannot see. A libssl or
    # libgcrypt upgrade sets no marker, but every long-running process keeps the
    # old mapping until restarted — so haproxy, postgres and meili can be serving
    # superseded crypto with every other signal green. Needs a service restart,
    # NOT a reboot, which is why it is named separately.
    restart_part =
      if restarts == [] do
        nil
      else
        "#{length(restarts)} service(s) still running superseded libraries " <>
          "(#{Enum.join(Enum.take(restarts, 5), ", ")}) — these need a RESTART, not a reboot"
      end

    # A package shipped a new conffile and dpkg kept ours; theirs is sitting
    # alongside as .dpkg-dist. This is the review that unpinning falco traded for.
    review_part =
      if review == [] do
        nil
      else
        "#{length(review)} config file(s) left for review by a package upgrade " <>
          "(#{Enum.join(Enum.take(review, 3), ", ")})"
      end

    reasons = Enum.reject([kernel_part, marker_part, restart_part, review_part], &is_nil/1)

    "#{host} has updates installed but not activated: #{Enum.join(reasons, "; ")}. " <>
      "Nothing is broken right now — schedule a drain and bounce. " <>
      "(2026-09-03: server4 sat 83 days behind on exactly this and died of a " <>
      "kernel bug the installed kernel had moved past.)"
  end

  defp fresh?(%{collected_at: %DateTime{} = ts}, now), do: DateTime.diff(now, ts, :second) < @stale_threshold_seconds

  defp fresh?(_, _), do: false

  defp ensure_map(m) when is_map(m), do: m
  defp ensure_map(_), do: %{}
end

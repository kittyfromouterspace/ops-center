defmodule OpsCenter.ControlPlane.Convergers.PatroniMember do
  @moduledoc """
  B-768: a Converger (manifest §2.12 / §3.8) for ONE divergence class — a host
  whose `patroni.service` is **active** but which is **absent from the Patroni
  DCS**. The unit says healthy; the cluster cannot see it. Nothing else closes
  this gap.

  ## Why this exists

  On 2026-07-28 a meili `zfs recv` filled a compute host's rpool. PostgreSQL hit
  `PANIC: could not write to WAL segment … No space left on device`, which killed
  Patroni's raft `_autoTickThread`. Patroni itself kept running — `systemctl
  is-active` said `active`, and its own log cheerfully repeated *"I am (a compute host),
  a secondary, and following a leader (a compute host)"* — while it had dropped out of
  the raft DCS entirely. Because the leader no longer saw a compute host as a member, it
  never created the `a compute host` replication slot, so PG looped
  `FATAL: could not start WAL streaming: ERROR: replication slot "server4" does
  not exist` and froze 627 MB behind.

  The storage alerts that fired at 03:23/03:34 **self-resolved at 03:38** once the
  transient ENOSPC passed. The consequence did not: the fleet ran 3 h with
  `PatroniMemberUnhealthy` paging and NO failover-eligible replica (the db voter is
  `nofailover: true` by design, B-206), i.e. a single a compute host failure away from a
  full database outage. Recovery was one `systemctl restart patroni`.

  That is a textbook §1.2-sharpening reconciliation gap: excellent detection, no
  action half. This Converger is the action half.

  ## The loop (§3.8)

  * OBSERVE — the LEADER'S view of cluster membership (`Infrastructure.Patroni`,
    which already prefers the leader's own view) plus each host's pumped
    `HostFact.services` unit state. Both are the lowest truth available: the raft
    DCS itself and systemd itself, not a cache.
  * DIAGNOSE — a host is divergent iff its `patroni.service` is `active` on a
    FRESH fact and its name is absent from the leader's member list.
  * CONVERGE — `Fusebox.Systemd.action(:restart, "patroni")` over Fusebox RPC,
    then block until the member reappears or the deadline passes. `patroni` is
    in fusebox's allow-list, but sudoers granted no patroni restart until
    B-2525, so every attempt from 2026-07 to 2026-11 failed with `sudo: a
    password is required`. `Rules.ConvergerActionFailing` now pages on that.
  * VERIFY — re-read the cluster; the host must now be a member.

  ## Safety

  * **Majority-view only.** B-446: a raft-partitioned member keeps serving a
    stale *local* DCS view, which is exactly how you'd manufacture a false
    "absent" verdict during the incident this watches for. Without a confirmed
    view we emit NO divergence. Fail-safe, not fail-busy. Since B-2525
    "confirmed" means a majority of voters agree (`Infrastructure.Patroni.quorum/2`),
    not "the endpoint that calls itself leader": on 2026-11-05 the wedged
    a compute host still called itself leader, and the leader's own view is unreachable
    whenever this node runs on the leader's host (hairpin).
  * **Never the leader.** A host absent from the member list cannot be the leader;
    the leader's name is also excluded explicitly, so this can never trigger a
    failover.
  * **`active` only.** A `failed`/`inactive` patroni unit is a different class
    (`ControlPlaneUnitFailed` owns it). This Converger owns exactly the *lie* —
    unit healthy, DCS blind — keeping it to one divergence class (§4 invariant 1).
  * **Stale facts never act.** A fact older than #{600}s yields nothing.
  * Gated by `:patroni_member_converger_mode`, default `:shadow` (§1.6 + the
    B-247 detect-before-act discipline): it logs the would-restart set and acts on
    nothing until an operator graduates it.

  ## Known scope limit

  Hosts are enumerated from `HostFact`, which is pumped by fusebox — so a
  `db_voters` node with no fusebox (the db voter) is observed but never converged. It
  is `nofailover` anyway, so its absence cannot cost an election; the compute pair
  that CAN win one is covered.
  """

  @behaviour OpsCenter.ControlPlane.Converger

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Infrastructure.Patroni
  alias OpsCenter.Topology

  require Logger

  @stale_after_seconds 600
  @patroni_unit "patroni.service"
  @restart_rpc_timeout_ms 30_000
  # Patroni needs ~20-30 s to rejoin raft and re-register in the DCS.
  @rejoin_deadline_ms 90_000
  @rejoin_poll_ms 5_000

  @impl true
  def name, do: :patroni_member

  @impl true
  def interval_ms, do: to_timeout(minute: 2)

  # A patroni restart is not free (it bounces the local PG). Rate-limit hard so a
  # host that cannot rejoin is restarted at most ~4x/hour, then just keeps paging.
  @impl true
  def rate_limit_ms, do: to_timeout(minute: 15)

  @impl true
  def mode, do: Application.get_env(:ops_center, :patroni_member_converger_mode, :shadow)

  @impl true
  def divergence_key(%{server: server}), do: {:patroni_member, server}

  @impl true
  def observe do
    # `authorize?: false` is REQUIRED, not incidental: HostFact's first policy is
    # `authorize_if actor_present()` under `access_type :strict`, and a Converger
    # tick has no actor — a bare `Ash.read/1` returns {:error, Forbidden} on EVERY
    # tick, which the Runner treats as a skipped observation. The converger would
    # then be permanently inert while looking, from the outside, exactly like a
    # healthy one with nothing to report (found on the 2026-07-28 deploy by rpc'ing
    # `observe/0` in prod rather than trusting shadow-mode silence). SafeRead is the
    # control-plane convention (a transient DB error must degrade, never raise).
    with {:ok, cluster} <- Patroni.cluster(),
         {:ok, facts} <- SafeRead.read(HostFact, authorize?: false),
         {:ok, fusebox_hosts} <- OpsCenter.Domain.Server.fusebox_backed_names() do
      {:ok, %{cluster: cluster, facts: facts, fusebox_hosts: fusebox_hosts}}
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  # B-3045: while a reboot wave holds a Patroni member mid-reboot, the wave is the
  # one writer acting on Patroni. A member that is momentarily "active but absent"
  # as it rejoins after its reboot must not be restarted by a second writer.
  def diagnose(%{cluster: cluster, facts: facts} = observed) do
    if OpsCenter.Maintenance.RebootWave.patroni_hold?(),
      do: [],
      else: cluster |> diagnose_from(facts) |> only_fusebox_hosts(Map.get(observed, :fusebox_hosts))
  end

  @doc """
  B-3047: drop divergences on hosts with no fusebox (`host_type: :vm`, the db voter).
  The converge step is a fusebox RPC; for a vm it can only `:nodedown` every
  tick (the B-959 shape). the db voter's patroni is a human recipe (runbook
  host-updates-pending.md). `nil` (an older observation) filters nothing.
  """
  def only_fusebox_hosts(divergences, nil), do: divergences

  def only_fusebox_hosts(divergences, %MapSet{} = hosts), do: Enum.filter(divergences, &MapSet.member?(hosts, &1.server))

  @impl true
  def converge(%{server: server}) do
    node = Topology.fusebox_node(server)

    case FirecrackerManager.fusebox_rpc(
           node,
           Fusebox.Systemd,
           :action,
           [:restart, "patroni"],
           @restart_rpc_timeout_ms
         ) do
      :ok ->
        Logger.warning(
          "PatroniMember converger: restarted patroni on #{server} (unit was active but " <>
            "absent from the DCS — B-768); waiting for it to rejoin"
        )

        await_rejoin(server, @rejoin_deadline_ms)

      other ->
        {:error, {:restart_failed, other}}
    end
  rescue
    e -> {:error, e}
  end

  @impl true
  def verify(%{server: server}) do
    case Patroni.cluster() do
      {:ok, %{leader_view: true} = cluster} ->
        if server in member_names(cluster),
          do: :ok,
          else: {:error, {:still_absent, server}}

      # No leader view to verify against — don't claim success, don't cry wolf.
      _ ->
        {:error, {:unverifiable, server}}
    end
  rescue
    e -> {:error, e}
  end

  # ---- pure decision core (tested) ----

  @doc """
  From the leader's cluster view + the pumped host facts, the divergent hosts.

  Emits NOTHING unless the view came from the leader (`leader_view: true`) — a
  non-leader view may be a stale local DCS view (B-446) and would fabricate
  "absent" verdicts for healthy hosts.
  """
  @spec diagnose_from(map(), [map()]) :: [map()]
  def diagnose_from(%{leader_view: true} = cluster, facts) do
    members = member_names(cluster)
    leader = leader_name(cluster)

    facts
    |> Enum.filter(&patroni_active_and_fresh?/1)
    |> Enum.map(& &1.server_name)
    |> Enum.reject(&(&1 in members))
    # Defensive: the leader is by construction a member, so it can never reach
    # here — but never, ever restart it.
    |> Enum.reject(&(&1 == leader))
    |> Enum.map(&%{server: &1, members: members, leader: leader})
  end

  def diagnose_from(_cluster, _facts), do: []

  @doc "Member names from a cluster view, as strings."
  @spec member_names(map()) :: [String.t()]
  def member_names(%{members: members}) when is_list(members), do: Enum.map(members, &member_field(&1, "member"))

  def member_names(_), do: []

  @doc "The leader's member name, or nil."
  @spec leader_name(map()) :: String.t() | nil
  def leader_name(%{members: members}) when is_list(members) do
    Enum.find_value(members, fn m ->
      if member_field(m, "role") == "leader" or member_field(m, "leader") == true,
        do: member_field(m, "member")
    end)
  end

  def leader_name(_), do: nil

  # Members are normalized to string-keyed maps by Infrastructure.Patroni, but
  # tolerate atom keys so tests and future callers can't be silently wrong.
  defp member_field(m, key) when is_map(m), do: Map.get(m, key) || Map.get(m, String.to_existing_atom(key))

  defp member_field(_, _), do: nil

  @doc """
  True iff this host's fact is fresh AND reports `patroni.service` active. A stale
  fact is never actionable (the pump is ~60 s); a non-active unit belongs to
  `ControlPlaneUnitFailed`, not here.
  """
  @spec patroni_active_and_fresh?(map()) :: boolean()
  def patroni_active_and_fresh?(%{collected_at: %DateTime{} = ts} = fact) do
    fresh? = DateTime.diff(DateTime.utc_now(), ts, :second) < @stale_after_seconds

    fresh? and unit_state(fact) == "active"
  end

  def patroni_active_and_fresh?(_), do: false

  defp unit_state(%{services: %{"units" => units}}) when is_map(units), do: Map.get(units, @patroni_unit)

  defp unit_state(_), do: nil

  # ---- helpers ----

  # Block until the member reappears in the leader's view, so `converge/1` is
  # synchronous and the Runner's immediate `verify/1` is meaningful (§1.2).
  defp await_rejoin(server, remaining_ms) when remaining_ms <= 0, do: {:error, {:rejoin_timeout, server}}

  defp await_rejoin(server, remaining_ms) do
    Process.sleep(@rejoin_poll_ms)

    case Patroni.cluster() do
      {:ok, %{leader_view: true} = cluster} ->
        if server in member_names(cluster),
          do: :ok,
          else: await_rejoin(server, remaining_ms - @rejoin_poll_ms)

      _ ->
        await_rejoin(server, remaining_ms - @rejoin_poll_ms)
    end
  end
end

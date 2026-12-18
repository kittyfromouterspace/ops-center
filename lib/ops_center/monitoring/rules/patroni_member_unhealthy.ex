defmodule OpsCenter.Monitoring.Rules.PatroniMemberUnhealthy do
  @moduledoc """
  B-358: detect a silently-degraded Patroni cluster — a **follower** that has
  gone absent or stopped streaming, which the existing `PatroniLeaderAbsent`
  rule (leader-only) and the B-118 deadman (leader-only) both miss.

  On 2026-06-22 `a compute host` sat OUT of the `ops_infra` cluster for hours with no
  alert (`replication slot "server4" does not exist` → WAL recycled), leaving
  only the leader + a `nofailover` voter: the cluster could not auto-fail-over,
  silently. This rule closes that blind spot.

  ## Detection (all from the live Patroni `/cluster` view)

    * **cannot auto-fail-over (critical):** a leader is present but NO
      failover-eligible replica is `streaming` (a replica is eligible when it is
      a `replica`, `state == "streaming"`, and not tagged `nofailover`). This is
      the a compute host symptom and the genuine outage risk.
    * **member degraded (warning):** a replica that is present but not
      `streaming` (e.g. `creating replica` stuck, `start failed`, `stopped`).
    * **member lagging (warning):** a streaming replica whose replication `lag`
      exceeds the byte threshold.
    * **expected member absent (warning):** only when `:patroni_expected_members`
      is configured (the Server registry is NOT a reliable source for the voter
      set — the db voter isn't even in it, several hosts carry no role), a configured
      member name that is missing from the cluster entirely.

  ## Why not resolve on a REST blip

  If `/cluster` is unreachable we emit a single `:warning` ("topology
  unreadable") rather than an empty list, so a transient network blip is itself
  visible. True DB-down is still covered by `PatroniLeaderAbsent`
  (pg_stat_replication) and the out-of-band deadman.

  Ships in shadow (route `:dashboard`) for one week per the §5.6 graduation
  process before it pages.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Infrastructure.Patroni
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :converger, action: nil, note: "Convergers.PatroniMember restarts a member absent from the DCS."}

  # Patroni reports replication lag in bytes. Streaming replicas normally sit at
  # 0; 100 MB is comfortably above replay jitter while still catching a stall.
  @lag_threshold_bytes 100_000_000

  @impl true
  def runbook_path, do: "patroni-member-unhealthy.md"

  @impl true
  def slo_id, do: "E"

  @impl true
  def route, do: :page

  # Shadow until 2026-06-29 (one week): vet for false positives on the dashboard
  # before it pages. Set to nil to graduate.
  @impl true
  def shadow_until, do: ~U[2026-06-29 00:00:00Z]

  @impl true
  def remediation_hint do
    "Run `patronictl -c /etc/patroni/patroni.yml list`. If a member is absent/`creating replica`/stuck: " <>
      "`systemctl restart patroni` on that host; if it stays stuck on a recycled WAL segment " <>
      "(`requested WAL segment ... has already been removed`), `patronictl reinit ops_infra <member> --force`. See B-207."
  end

  @impl true
  def evaluate do
    case Patroni.cluster() do
      {:ok, %{members: members} = view} ->
        absent = majority_absent_findings(view)
        absent_scopes = MapSet.new(absent, & &1.scope_key)

        # A configured-absent and a majority-absent finding for the same member
        # would be two alerts about one fact; keep the majority one (it carries
        # the vote count).
        (members |> findings_for() |> Enum.reject(&MapSet.member?(absent_scopes, &1.scope_key))) ++
          absent ++ divergence_findings(view)

      {:error, reason} ->
        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: "patroni-rest",
            severity: :warning,
            message: "Could not read Patroni topology (#{inspect(reason)}) — HA visibility degraded",
            metadata: %{"reason" => inspect(reason)}
          }
        ]
    end
  end

  # B-446: members disagreeing about the cluster IS the raft-partition tell —
  # on 2026-07-02 a wedged a compute host served a stale "everything streaming" view
  # while the leader had already expired its member key. Warn on divergence
  # even when the selected (leader) view looks healthy.
  @doc false
  @spec divergence_findings(map()) :: [Finding.t()]
  def divergence_findings(%{divergent: true} = view) do
    views = Map.get(view, :views, %{})

    summary = Enum.map_join(views, "; ", fn {ip, s} -> "#{ip}: [#{s}]" end)

    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: "divergent-views",
        severity: :warning,
        message: "Patroni members disagree about the cluster (stale raft view / partition?) — #{summary}",
        metadata: %{"views" => views}
      }
    ]
  end

  def divergence_findings(_view), do: []

  # B-2525: a member some view still lists but the majority of voters no longer
  # does — the raft-wedge signature (2026-11-05 + 11-07, a compute host). Named
  # explicitly so the page says WHICH host dropped out, not only that the
  # cluster cannot fail over. PatroniMember restarts it.
  @doc false
  @spec majority_absent_findings(map()) :: [Finding.t()]
  def majority_absent_findings(%{quorum: %{absent_members: [_ | _] = absent} = q}) do
    Enum.map(absent, fn name ->
      %Finding{
        rule_module: __MODULE__,
        scope_key: "absent:#{name}",
        severity: :warning,
        message:
          "Patroni member #{name} is absent from the majority view (#{q.leader} leads, " <>
            "#{length(q.confirmed_members)}/#{q.voters} voters confirmed) — a raft-wedged or partitioned " <>
            "member. Convergers.PatroniMember restarts it; if this persists, run `systemctl restart patroni` on #{name}.",
        metadata: %{
          "member" => name,
          "leader" => q.leader,
          "confirmed_members" => q.confirmed_members
        }
      }
    end)
  end

  def majority_absent_findings(_view), do: []

  @doc """
  Pure evaluation over a list of normalized Patroni members (see
  `Patroni.normalize_member/1`). Public so it can be unit-tested without the
  network.
  """
  @spec findings_for([map()]) :: [Finding.t()]
  def findings_for(members) when is_list(members) do
    leader = Enum.find(members, & &1["leader"])
    replicas = Enum.filter(members, &(&1["role"] == "replica"))

    eligible_streaming =
      Enum.filter(replicas, &(&1["state"] == "streaming" and &1["nofailover"] != true))

    cannot_failover_findings(leader, eligible_streaming, members) ++
      degraded_findings(replicas) ++
      lagging_findings(replicas) ++
      expected_absent_findings(members)
  end

  defp cannot_failover_findings(nil, _eligible, _members), do: []
  defp cannot_failover_findings(_leader, eligible, _members) when eligible != [], do: []

  defp cannot_failover_findings(leader, [], members) do
    [
      %Finding{
        rule_module: __MODULE__,
        scope_key: nil,
        severity: :critical,
        message:
          "Patroni cannot auto-fail-over: leader #{leader["member"]} is up but NO failover-eligible replica is streaming (#{summarize(members)})",
        metadata: %{"members" => members}
      }
    ]
  end

  defp degraded_findings(replicas) do
    replicas
    |> Enum.reject(&(&1["state"] == "streaming"))
    |> Enum.map(fn m ->
      %Finding{
        rule_module: __MODULE__,
        scope_key: "member:#{m["member"]}",
        severity: :warning,
        message: "Patroni member #{m["member"]} is #{m["state"] || "in an unknown state"} (not streaming)",
        metadata: %{"member" => m}
      }
    end)
  end

  defp lagging_findings(replicas) do
    replicas
    |> Enum.filter(&(&1["state"] == "streaming" and is_integer(&1["lag"]) and &1["lag"] > @lag_threshold_bytes))
    |> Enum.map(fn m ->
      %Finding{
        rule_module: __MODULE__,
        scope_key: "lag:#{m["member"]}",
        severity: :warning,
        message: "Patroni member #{m["member"]} replication lag #{m["lag"]} bytes (> #{@lag_threshold_bytes})",
        metadata: %{"member" => m}
      }
    end)
  end

  defp expected_absent_findings(members) do
    case Application.get_env(:ops_center, :patroni_expected_members) do
      names when is_list(names) ->
        present = MapSet.new(members, & &1["member"])

        names
        |> Enum.reject(&MapSet.member?(present, &1))
        |> Enum.map(fn name ->
          %Finding{
            rule_module: __MODULE__,
            scope_key: "absent:#{name}",
            severity: :warning,
            message: "Expected Patroni member #{name} is absent from the cluster",
            metadata: %{"expected_member" => name}
          }
        end)

      _ ->
        []
    end
  end

  defp summarize(members) do
    members
    |> Enum.map_join(", ", fn m -> "#{m["member"]}=#{m["role"]}/#{m["state"]}" end)
    |> case do
      "" -> "no members reported"
      s -> "members: #{s}"
    end
  end
end

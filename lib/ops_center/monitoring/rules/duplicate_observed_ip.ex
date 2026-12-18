defmodule OpsCenter.Monitoring.Rules.DuplicateObservedIp do
  @moduledoc """
  B-079: **Two replicas report the same `observed_ip` on one server.**

  ## Why this exists

  Each VM gets a unique fc-bridge IP, hash-derived from its artifact
  within the project's /29 pool (`OpsCenter.Domain.NetworkPool`). Two
  VMs sharing one IP on a host is never correct — they fight over the
  ARP/neighbor entry and the host misdelivers packets between them.

  On 2026-06-03 the blog VM was placed onto `172.20.1.11`,
  `build_agent`'s static IP, because the pool allocator did not reserve
  static IPs. Both VMs answered ARP for `.11`; build_agent's Erlang
  distribution and HTTP traffic intermittently landed on blog, producing
  `nodedown`/`timeout` flaps that took the entire build pipeline down for
  hours. Nothing surfaced it — the control plane saw two healthy replicas
  at the same address and said nothing.

  `NetworkPool` now reserves every project's static `vm_ip`, so the
  allocator can no longer *create* this collision. This rule is the
  detector for the residual cases the allocator can't prevent: a manual
  `fusebox-ctl` placement, a stale env file, a half-reaped swap that left
  the old VM at an IP a new VM then took, or simply two heartbeats racing
  through a misconfiguration. Manifest §1.6 — the signal must be visible
  before an automated reaction (or a human) trips over it.

  ## Detection

  Group `ReplicaState` rows by `(server_id, observed_ip)` over fresh
  heartbeats (within `#{120}s`, so we ignore stale rows from reaped VMs)
  and fire when a group holds more than one *replica*.

  B-1437 widened this from "more than one distinct *project*". The original
  scope was right when it was written: pre-B-409 a project had at most one VM
  per server, so a same-project duplicate could only be a transient artifact
  and the real hazard was two projects colliding. Co-located placements made
  two VMs of one project on one host a NORMAL configuration — and turned that
  deliberate exclusion into a blind spot. On a build host 2026-09-08 `example_app`'s
  `build` and `parse` placements both held `172.20.7.44`; both rows were
  fresh, both said `ok`, and this rule stayed silent for the entire outage
  because the collision was within one project.

  Since the `ReplicaState` identity is `(project, server, placement_name)`
  (B-396), two rows in one `(server, ip)` group are always two distinct VMs —
  so counting replicas is both the stricter predicate and the correct one. It
  strictly subsumes the cross-project case it replaces.

  `observed_ip` is written solely by `Fusebox.HeartbeatPump` from kernel
  truth (manifest §1.4), so a duplicate here is a duplicate in reality,
  not a cache artifact.

  ## Scope

  One finding per colliding `(server, ip)`; `scope_key` is
  `"<server>:<ip>"`. Cross-project (evaluated by `MonitoringTick`,
  1-minute cadence). Ships in shadow until #{"2026-06-10"}, then pages.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Monitoring.Finding

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :agent, action: :recycle_vm, note: "Recycling one of the two VMs re-derives its IP from the pool."}

  # Only trust a heartbeat this fresh — a reaped VM leaves a stale row
  # with its old IP for a tick or two; we must not page on history.
  @heartbeat_fresh_seconds 120

  @shadow_until ~U[2026-06-10 00:00:00Z]

  @impl true
  def runbook_path, do: "duplicate-observed-ip.md"

  @impl true
  def route, do: :page

  @impl true
  def shadow_until, do: @shadow_until

  @impl true
  def slo_id, do: "A"

  @impl true
  def remediation_hint do
    "Two VMs share one fc-bridge IP on a host — they fight over the neighbor entry and the host " <>
      "misdelivers packets between them (the 2026-06-03 build outage). Identify both VMs " <>
      "(`fusebox-ctl list` on the host), stop the one that should not own the IP, and confirm the " <>
      "project's ServerNetworkPool does not overlap another project's static vm_ip (B-079). " <>
      "If both VMs belong to ONE project, this is the co-located-placement collision (B-1437): " <>
      "re-actuate the later placement — the allocator now pins each sibling to the address it " <>
      "actually holds and moves the loser off. Across two projects, the agent action is an approved " <>
      "recycle_vm (B-1609) of the one that should not own the IP; it refuses co-located placements."
  end

  @impl true
  def evaluate do
    with {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, projects} <- safe_read(Project),
         {:ok, servers} <- safe_read(Server) do
      findings(
        %{replicas: replicas, projects: projects, servers: servers},
        DateTime.utc_now()
      )
    else
      _ -> []
    end
  end

  @doc """
  Pure decision core: given the read collections and a reference time,
  return one finding per `(server, ip)` carrying more than one replica.
  Split out from `evaluate/0` so it is unit-testable without a database.
  """
  @spec findings(map(), DateTime.t()) :: [Finding.t()]
  def findings(%{} = data, %DateTime{} = now) do
    project_slug = Map.new(data.projects, &{&1.id, &1.slug})
    server_name = Map.new(data.servers, &{&1.id, &1.name})

    data.replicas
    |> Enum.filter(&fresh_with_ip?(&1, now))
    |> Enum.group_by(&{&1.server_id, &1.observed_ip})
    |> Enum.flat_map(fn {{server_id, ip}, group} ->
      if length(group) > 1 do
        [build_finding(server_id, ip, group, server_name, project_slug)]
      else
        []
      end
    end)
  end

  defp fresh_with_ip?(%{observed_ip: ip, last_heartbeat_at: %DateTime{} = ts}, now) when is_binary(ip) and ip != "" do
    DateTime.diff(now, ts, :second) <= @heartbeat_fresh_seconds
  end

  defp fresh_with_ip?(_, _now), do: false

  defp build_finding(server_id, ip, group, server_name, project_slug) do
    server = Map.get(server_name, server_id, server_id)

    slugs =
      group
      |> Enum.map(&Map.get(project_slug, &1.project_id, &1.project_id))
      |> Enum.uniq()
      |> Enum.sort()

    placements = group |> Enum.map(&placement_of/1) |> Enum.sort()

    %Finding{
      rule_module: __MODULE__,
      scope_key: "#{server}:#{ip}",
      severity: :critical,
      message:
        "IP collision on #{server}: #{ip} is claimed by #{length(group)} VMs " <>
          "(#{claimants(slugs, placements)}). Two VMs sharing one fc-bridge IP misdeliver " <>
          "packets — the 2026-06-03 build-pipeline outage.",
      metadata: %{
        "server" => to_string(server),
        "observed_ip" => ip,
        "projects" => Enum.map(slugs, &to_string/1),
        "placements" => Enum.map(placements, &to_string/1)
      }
    }
  end

  # Name the colliding VMs the way an operator needs to act on them: across
  # projects the slugs identify them, within one project (B-1437) the slug is
  # the same for both and only the placement labels tell them apart.
  defp claimants([slug], placements), do: "#{slug} placements: #{Enum.join(placements, ", ")}"
  defp claimants(slugs, _placements), do: "projects: #{Enum.join(slugs, ", ")}"

  defp placement_of(%{placement_name: name}) when is_binary(name) and name != "", do: name
  defp placement_of(_), do: "default"
end

defmodule OpsCenter.Monitoring.Rules.BuildAgentDown do
  @moduledoc """
  B-082: **The build pipeline is not working even though the build VM looks present.**

  ## Why this exists

  `Fusebox.HeartbeatPump` derives a replica's `health` from *VM presence*
  (a `firecracker --id <name>` process in the kernel table), not from app
  liveness. For every project except build_agent that gap is covered by
  the in-VM `/health` probe (B-072 `AppDownVmPresent`). build_agent has no
  public `/health`, and its real liveness signal is *"is it in the fusebox
  cluster and claiming builds?"* — which nothing monitored.

  On 2026-06-03 build_agent's BEAM died and came back **mis-identified**
  (wrong node name/cookie from a contaminated env, B-081). It was therefore
  not in the fusebox cluster and claimed no builds, yet its
  `ReplicaState.health` stayed `:ok` because the VM process existed. The
  build pipeline was silently down for ~40 min; the only reason anyone
  noticed was a human watching a stuck build.

  ## Detection — two independent signals, fire on either

  1. **Cluster membership.** RPC each configured fusebox node for its
     connected-node list (`:erlang.nodes(:connected)`). build_agent connects
     to fusebox via `Node.connect/1` (`rel/vm.args.eex` `-connect_all false`),
     so a healthy build_agent appears there as `build_agent…@<ip>`. If it is
     absent from *every* fusebox node that answered, the cluster is up but
     build_agent is not in it (dead BEAM, or the 2026-06-03 wrong-cookie
     identity case). If no fusebox node answered at all the status is
     `:unknown` and we stay quiet — an unreachable fusebox is
     `FuseboxPeerUnreachable`'s job, not ours, and we must not double-page.

  2. **Queue moving backwards.** A `:queued` `build_queue` row older than
     `#{300}s` with no claim means work is piling up that nothing is
     picking up — a healthy build_agent claims within ~5s
     (`BuildAgent.QueuePoller`). `:building` rows are handled separately by
     `StaleBuildReaper`; here we only care that *new* work is being claimed.

  The two are complementary: signal 1 is a continuous liveness check that
  fires even with an empty queue (silent death); signal 2 catches "connected
  but not claiming" (claim path broken, build crash-looping).

  ## Scope

  One finding, `scope_key: "build_agent"` (the pipeline is a singleton).
  Cross-project — evaluated by `MonitoringTick` on the 1-minute cadence.
  Ships in shadow until #{"2026-06-10"}, then routes `:notify`. Promotion to
  `:page` is the follow-up once a shadow week confirms it does not flap on
  build_agent's own self-deploy window (manifest §1.6).
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.Finding

  require Ash.Query
  require Logger

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{
      owner: :agent,
      action: :recycle_vm,
      note:
        "Recycle when the VM's heartbeat is stale (BEAM dead): build_agent is single-homed, and " <>
          "VmRecycle allows a single-homed recycle only when its one replica is already " <>
          "unhealthy (2026-10-07). A queue-only stall on a live VM carries no target and stays human."
    }

  # A healthy build_agent claims a :queued row within ~5s. 5 min of an
  # unclaimed queue means the pipeline is not moving.
  @queue_stale_seconds 300

  # B-133: host-truth freshness. A build_agent recreate-swap renames the BEAM
  # node, and the cluster reconnection lags — so `:erlang.nodes(:connected)`
  # briefly omits build_agent even though its VM is up. If a build_agent replica
  # has a heartbeat at least this fresh (Fusebox posts presence from the kernel
  # scan even while the in-VM BEAM is mid-reconnect), the VM is alive and
  # "absent from the cluster" is reconnection lag, not an outage — suppress it.
  @host_truth_fresh_seconds 120

  # Per-fusebox-node RPC budget for the connected-node list. Short — this
  # is a cheap local BIF on the remote node.
  @rpc_timeout_ms 5_000

  # build_agent's BEAM node name is `build_agent@<ip>` or, when the env
  # carries an artifact-hash suffix, `build_agent_<hash>@<ip>`. Match on the
  # release-name prefix so both shapes are recognised. No other fleet node
  # name starts with this.
  @build_agent_node_prefix "build_agent"

  # B-133: pushed 2026-06-10 → 2026-06-17. The "absent from connected nodes"
  # signal false-positives during the build_agent swap reconnection window
  # (active right now while build_agent is healthy). Hold the flip until it's
  # gated on host-truth (B-122 #4) so a deploy doesn't notify a false alarm.
  @shadow_until ~U[2026-06-17 00:00:00Z]

  @impl true
  def runbook_path, do: "build-agent-down.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: @shadow_until

  @impl true
  def slo_id, do: nil

  @impl true
  def remediation_hint do
    "The build pipeline is not claiming work. Check build_agent is in the fusebox cluster " <>
      "(`Node.list` on a fusebox node should show `build_agent…@…`). If absent or mis-identified " <>
      "(wrong cookie/node name from a contaminated env, B-081): push env + restart the VM " <>
      "(`init-extra.sh`), or rebuild it with `ansible-playbook playbooks/rebuild-build-vm.yml`. " <>
      "See runbook build-agent-down.md."
  end

  @impl true
  def defer_when do
    # build_agent's own self-deploy briefly drops it from the cluster and
    # can stall the queue; widen the queue window during a deploy of the
    # build_agent project so a normal swap does not look like an outage.
    [{:project_deploy, threshold_multiplier: 2.0}]
  end

  @impl true
  def evaluate do
    now = DateTime.utc_now()

    cluster = cluster_membership()

    queued =
      case safe_read(BuildQueue) do
        {:ok, rows} -> rows
        _ -> []
      end

    host_alive? = build_agent_host_alive?(now)

    cluster
    |> findings(queued, host_alive?, now)
    |> Enum.map(&with_recycle_target(&1, host_alive?))
  rescue
    e ->
      Logger.warning("BuildAgentDown.evaluate failed: #{Exception.message(e)}")
      []
  end

  @doc """
  Pure decision core. Given the cluster-membership status
  (`:present | :absent | :unknown`), the current `build_queue` rows, whether
  host-truth says the build_agent VM is alive (a fresh heartbeat), and a
  reference time, return at most one finding. Split from `evaluate/0` so it
  is unit-testable without a database or a live cluster.

  `host_alive?` gates the cluster signal only (B-133): an `:absent` cluster
  reading while the VM is demonstrably up is BEAM reconnection lag, not an
  outage. The queue-staleness signal is independent of it.
  """
  @spec findings(:present | :absent | :unknown, [struct()], boolean(), DateTime.t()) ::
          [Finding.t()]
  def findings(cluster, build_queue_rows, host_alive?, %DateTime{} = now) do
    stale_queued = Enum.filter(build_queue_rows, &stale_queued?(&1, now))

    reasons =
      []
      |> add_cluster_reason(cluster, host_alive?)
      |> add_queue_reason(stale_queued, now)

    case reasons do
      [] ->
        []

      _ ->
        [
          %Finding{
            rule_module: __MODULE__,
            scope_key: "build_agent",
            severity: :warning,
            message: "build_agent pipeline liveness: " <> Enum.join(reasons, "; "),
            metadata: %{
              "cluster_membership" => to_string(cluster),
              "host_alive" => host_alive?,
              "stale_queued_count" => length(stale_queued),
              "stale_queued_ids" => Enum.map(stale_queued, & &1.id)
            }
          }
        ]
    end
  end

  # B-133: host-truth wins over BEAM cluster membership. If the VM is alive
  # (fresh heartbeat) an `:absent` reading is reconnection lag — suppress it.
  defp add_cluster_reason(reasons, :absent, false),
    do: reasons ++ ["absent from the fusebox cluster (no `build_agent…` node connected)"]

  defp add_cluster_reason(reasons, _cluster, _host_alive?), do: reasons

  defp add_queue_reason(reasons, [], _now), do: reasons

  defp add_queue_reason(reasons, stale, now) do
    oldest = Enum.min_by(stale, & &1.inserted_at, DateTime)
    age = DateTime.diff(now, oldest.inserted_at, :second)

    reasons ++
      [
        "#{length(stale)} build(s) :queued and unclaimed (oldest #{age}s, >#{@queue_stale_seconds}s)"
      ]
  end

  defp stale_queued?(%{status: :queued, inserted_at: %DateTime{} = ts}, now) do
    DateTime.diff(now, ts, :second) > @queue_stale_seconds
  end

  defp stale_queued?(_, _now), do: false

  # ── Host-truth liveness (B-133) ───────────────────────────────────────

  # True if any build_agent replica has a heartbeat fresher than the host-truth
  # window. Fusebox's HeartbeatPump posts presence from the kernel scan, so this
  # is fresh whenever the VM process exists — even mid-BEAM-reconnect.
  # The recycle target (project + server) rides the finding only when the host
  # signal says the VM is dead — the one case VmRecycle's single-homed fence
  # allows. A stalled queue on a live VM gets no target: recycling it would kill
  # in-flight builds on a judgement call.
  defp with_recycle_target(%Finding{metadata: meta} = finding, false = _host_alive?) do
    case build_agent_server() do
      nil ->
        finding

      server ->
        %{
          finding
          | metadata: Map.merge(meta, %{"project_slug" => "build_agent", "server_name" => server})
        }
    end
  end

  defp with_recycle_target(finding, _host_alive?), do: finding

  defp build_agent_server do
    with {:ok, [project | _]} <- safe_read(Ash.Query.filter(Project, slug == "build_agent")),
         {:ok, [replica]} <-
           ReplicaState
           |> Ash.Query.filter(project_id == ^project.id)
           |> Ash.Query.load(:server)
           |> safe_read(),
         %{name: name} <- replica.server do
      name
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp build_agent_host_alive?(now) do
    with {:ok, [project | _]} <-
           safe_read(Ash.Query.filter(Project, slug == "build_agent")),
         {:ok, replicas} <-
           safe_read(Ash.Query.filter(ReplicaState, project_id == ^project.id)) do
      Enum.any?(replicas, &fresh_heartbeat?(&1, now))
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp fresh_heartbeat?(%{last_heartbeat_at: %DateTime{} = ts}, now) do
    DateTime.diff(now, ts, :second) <= @host_truth_fresh_seconds
  end

  defp fresh_heartbeat?(_, _now), do: false

  # ── Cluster membership ────────────────────────────────────────────────

  # :present  — build_agent is connected to at least one fusebox node.
  # :absent   — at least one fusebox node answered and none saw build_agent.
  # :unknown  — no fusebox node answered (don't page; FuseboxPeerUnreachable
  #             owns that failure mode).
  @spec cluster_membership() :: :present | :absent | :unknown
  defp cluster_membership do
    results = Enum.map(FirecrackerManager.configured_servers(), &member_via_fusebox/1)

    cond do
      Enum.any?(results, &(&1 == :present)) -> :present
      Enum.any?(results, &(&1 == :absent)) -> :absent
      true -> :unknown
    end
  end

  defp member_via_fusebox(server) do
    node = FirecrackerManager.fusebox_node(server)
    FirecrackerManager.ensure_fusebox_cookie(node)

    case :rpc.call(node, :erlang, :nodes, [:connected], @rpc_timeout_ms) do
      nodes when is_list(nodes) ->
        if Enum.any?(nodes, &build_agent_node?/1), do: :present, else: :absent

      _badrpc ->
        :unknown
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp build_agent_node?(node) do
    name = node |> to_string() |> String.split("@") |> List.first()
    name == @build_agent_node_prefix or String.starts_with?(name, @build_agent_node_prefix <> "_")
  end
end

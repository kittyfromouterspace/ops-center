defmodule OpsCenter.Monitoring.Rules.AppHeartbeatStale do
  @moduledoc """
  B-337 / B-299: **a kernel-up VM whose app is dead** — the pump-up-app-dead
  blind spot, for *every* role.

  The single app-dead alert. It supersedes the HTTP-only `AppHealthCritical`
  (B-247, retired) by keying on the one signal that is universal across roles:
  the in-VM `ReplicaState.app_last_heartbeat_at`. The Fusebox host pump keeps
  `last_heartbeat_at` + `health=ok` fresh for any *kernel-running* firecracker
  process, so a crashed/never-bound app (secrets-401 boot loop, a config-provider
  crash before `heart`, a NIF on_load failure, OOM) looks `:converged` while it
  serves nothing — the shape that left third_app + other_app silently dead for
  **3 days** (2026-06-19). Because the in-VM `HeartbeatSender` posts for HTTP and
  non-HTTP roles alike, this also covers the singletons `AppHealthCritical` never
  could (the `example_app_ingest` crash-loop that ran ~13 h undetected, B-299).

  ## Audit trail, not the only safety net

  The reconciler now **self-heals** this exact condition (B-337: past its recreate
  threshold it stops the dead VM and recreates it with a fresh boot-token), so
  this rule is `:notify` — the visible record of what convergence is doing, and
  the catch for when the self-heal is held (peer-protection) or keeps failing. It
  escalates to `:critical` severity when **all** of a project's replicas are
  app-dead (a real user-facing outage — no peer serving), `:warning` when only
  some are (a peer still serves).

  ## Fires when

  For each project (not paused, not mid-deploy): a replica is kernel-up
  (`observed_version == desired_version`, pump `health == :ok`) AND has posted an
  in-VM heartbeat before (`app_last_heartbeat_at` non-nil) that has now lapsed
  past `#{300}s`. One finding per project.

  ## Quiet by design

    * **Pump-only replica** (`app_last_heartbeat_at` nil) — never posted in-VM, so
      there is no app clock to judge; exempt (matches the reconciler's
      B-284/B-337 nil-clock exemption), UNLESS the host probe has a fresh
      `no_ip` or `http_error` reading (B-38): then the app is not serving and
      this fires, with no self-heal behind it.
    * **Paused project** — VMs intentionally stopped.
    * **Deploy in flight** — a swap open now or ended < #{div(300, 60)} min ago: a
      brief stale window during `start_app → migrate → health_check` is normal.
      Only for the first #{div(1800, 60)} min of a dead app clock, though: a
      build that never boots makes the reconciler swap and roll back in a loop,
      which would otherwise hide the outage indefinitely (B-2334).
    * **VM genuinely down** (`health != :ok`) — that is `AllReplicasDown` /
      `HAProxyDown`'s job; this rule is specifically the *kernel-up* masked case.

  Ships in `:shadow` until 2026-06-30, then `:notify`.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.Placements
  alias OpsCenter.ControlPlane.ReplicaCpu
  alias OpsCenter.Domain.AppReachability
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  # B-1610: who remediates this rule's alerts (see Rule.remediation/0).
  @impl true
  def remediation,
    do: %{owner: :converger, action: nil, note: "Reconciler B-337: stop + recreate with a fresh boot token."}

  # How long the in-VM app heartbeat may lapse on a kernel-up replica before this
  # fires. Sits between the reconciler's B-284 await threshold (240s) and its
  # B-337 recreate threshold (600s), so the operator sees the condition as the
  # self-heal is deciding to act.
  @stale_seconds 300
  # A swap (and its migrate + health_check) gets this long to settle before a
  # stale in-VM clock counts as an outage rather than normal deploy flapping.
  @swap_grace_seconds 300

  # ...but no deploy exempts an app that has been dead this long (B-2334).
  @deploy_exempt_max_seconds 1800

  # B-38: probe readings that prove an app which never reported is not serving.
  @never_reported_dead_probes ~w(no_ip http_error)

  @impl true
  def runbook_path, do: "app-heartbeat-stale.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: ~U[2026-06-30 00:00:00Z]

  @impl true
  def slo_id, do: "A"

  @impl true
  def remediation_hint do
    "A kernel-running VM's app has stopped heartbeating — crash-loop or a boot " <>
      "that died before serving (secrets-401 loop, config-provider crash, NIF " <>
      "on_load, OOM). The reconciler self-heals this (B-337: stop → recreate with " <>
      "a fresh boot-token); if it persists, the self-heal is held or failing — " <>
      "check the VM app logs. See runbook app-heartbeat-stale.md."
  end

  @impl true
  def evaluate do
    now = DateTime.utc_now()

    with {:ok, replicas} <- safe_read(ReplicaState),
         {:ok, projects} <- safe_read(Project),
         {:ok, servers} <- safe_read(Server),
         {:ok, intents} <- safe_read(ProjectIntent) do
      project_by_id = Map.new(projects, &{&1.id, &1})
      server_name_by_id = Map.new(servers, &{&1.id, &1.name})
      intent_by_pid = Map.new(intents, &{&1.project_id, &1})
      paused_ids = paused_project_ids(intents)
      total_by_pid = Enum.frequencies_by(replicas, & &1.project_id)

      desired_by_replica =
        desired_by_replica(replicas, project_by_id, server_name_by_id, intent_by_pid)

      # B-1546: CPU evidence for the replicas whose clock is already stale — the
      # only ones a frozen "ok" verdict could be hiding.
      cpu_by_key =
        replicas
        |> Enum.filter(&clock_stale?(&1, now))
        |> Enum.map(&replica_key/1)
        |> ReplicaCpu.recent_cores_by_key(now: now)

      dead = Enum.filter(replicas, &app_dead?(&1, desired_by_replica, now, cpu_by_key))
      in_deploy = deploying_project_ids(dead, now)

      findings(dead, total_by_pid, project_by_id, paused_ids, in_deploy, now)
    else
      _ -> []
    end
  end

  @doc """
  Pure core: from the list of app-dead replicas, build at most one finding per
  project (known, not paused, not mid-deploy). `:critical` when every replica of
  the project is app-dead, `:warning` when a peer still serves. Separated from
  `evaluate/0` so tests need no DB.
  """
  def findings(dead, total_by_pid, project_by_id, paused_ids, in_deploy_ids, now \\ DateTime.utc_now()) do
    dead
    |> Enum.reject(&MapSet.member?(paused_ids, &1.project_id))
    |> Enum.reject(&deploy_exempt?(&1, in_deploy_ids, now))
    |> Enum.group_by(& &1.project_id)
    |> Enum.flat_map(fn {project_id, dead_replicas} ->
      case Map.get(project_by_id, project_id) do
        nil ->
          []

        project ->
          [
            build_finding(
              project,
              dead_replicas,
              Map.get(total_by_pid, project_id, length(dead_replicas)),
              now
            )
          ]
      end
    end)
  end

  @doc """
  True when this replica is kernel-up (version-converged, pump `health: :ok`) but
  its in-VM app heartbeat has lapsed past the threshold. A nil app clock
  (pump-only) is never app-dead here. Public for tests.

  `desired_by_replica` maps a replica's `{project_id, server_id, placement_name}`
  to that replica's **effective** desired version — the placement's own pin where
  it has one, the project intent's rolling version otherwise (B-396). Resolving
  it in `evaluate/0` keeps this predicate pure.

  B-699: this used to compare against `intent.desired_version` directly, which is
  the PROJECT-level version. A `version_pinned` placement sits on its own pin by
  design, so that equality could never hold and the rule was structurally blind to
  every pinned placement. example_app's pinned `build` — the sole indexer — sat in
  an `eaddrnotavail` crash-loop for ~12 h with a frozen app clock and this rule,
  live and unshadowed since 2026-06-30, could not see it.

  B-1546: `cpu_by_key` maps the same key to the replica's recent host-charged CPU
  rate (`ReplicaCpu`). The B-654 "self-reports healthy" exemption only holds while
  that CPU is NOT idle: a killed app freezes `app_status` at "ok", and an idle VM
  with a silent clock is dead, not busy. A missing rate keeps the exemption.
  """
  def app_dead?(replica, desired_by_replica, now, cpu_by_key \\ %{}) do
    desired = Map.get(desired_by_replica, replica_key(replica))

    not is_nil(desired) and
      replica.health == :ok and
      replica.observed_version == desired and
      (clock_dead?(replica, now, cpu_by_key) or never_reported_dead?(replica, now))
  end

  defp clock_dead?(replica, now, cpu_by_key) do
    match?(%DateTime{}, replica.app_last_heartbeat_at) and
      DateTime.diff(now, replica.app_last_heartbeat_at, :second) > @stale_seconds and
      not verdict_exempt?(replica, Map.get(cpu_by_key, replica_key(replica)))
  end

  # B-38: a replica whose app has never posted a heartbeat used to be exempt
  # outright ("no signal to judge"). The host probe IS a signal: a fresh
  # `no_ip` or `http_error` reading means the app is not serving. On 2026-12-23
  # such a replica read converged + health ok for 10 minutes and nothing fired.
  # `unreachable` is left out on purpose: a worker with no HTTP listener reads
  # that way and is healthy.
  defp never_reported_dead?(replica, now) do
    is_nil(replica.app_last_heartbeat_at) and
      Map.get(replica, :app_probe_status) in @never_reported_dead_probes and
      AppReachability.reachable(replica, now) == false
  end

  @doc false
  def replica_key(replica) do
    {replica.project_id, replica.server_id, Map.get(replica, :placement_name) || "default"}
  end

  # B-699/B-396: each replica converges to its PLACEMENT's effective version, so
  # resolve the pin the same way the reconciler does rather than comparing against
  # the project-level intent. `Placements.version/4` returns the placement's own
  # desired_version when it has one and falls back to the intent's rolling version
  # otherwise, so unpinned placements behave exactly as before.
  defp desired_by_replica(replicas, project_by_id, server_name_by_id, intent_by_pid) do
    Map.new(replicas, fn replica ->
      project = Map.get(project_by_id, replica.project_id)
      server_name = Map.get(server_name_by_id, replica.server_id)
      intent = Map.get(intent_by_pid, replica.project_id)
      placement = replica.placement_name || "default"

      desired =
        if is_map(project) and is_binary(server_name) and is_map(intent) do
          Placements.version(project, server_name, placement, intent).desired_version
        else
          intent && intent.desired_version
        end

      {replica_key(replica), desired}
    end)
  end

  # B-654: the app's most-recent liveness self-report says it is HEALTHY — a busy
  # indexer (build/parse) that went heartbeat-quiet during a long index/parse job
  # posts `app_status: "ok"` (not stalled) before it heads down. Clock-silence from a
  # self-reported-healthy app is BUSY, not dead; alerting on it is the 2026-07-19
  # false positive, and matches the reconciler which no longer recreates it (B-654,
  # verdict-gated). A genuinely wedged app reports "degraded"; an app that never got
  # healthy (the B-299 migrate-hang) reports nil / not-"ok" and is still flagged; a
  # dead HTTP app is caught by its own /health check.
  #
  # B-1546: but only while the host CPU says it is working. A KILLED app never posts
  # again, so its verdict freezes at "ok" for ever — 2026-09-14, example_app
  # ingest/build/compute were exempted here for ~11h, idling at 0.04 cores in a 401
  # boot loop. Idle CPU lifts the exemption; no CPU evidence (nil) keeps it.
  defp verdict_exempt?(%{app_status: "ok"}, cpu_cores), do: not ReplicaCpu.idle?(cpu_cores)
  defp verdict_exempt?(_replica, _cpu_cores), do: false

  defp clock_stale?(%{app_last_heartbeat_at: %DateTime{} = ts}, now), do: DateTime.diff(now, ts, :second) > @stale_seconds

  defp clock_stale?(_replica, _now), do: false

  defp build_finding(project, dead_replicas, total, now) do
    dead_count = length(dead_replicas)
    all_dead? = dead_count >= total and total > 0
    severity = if all_dead?, do: :critical, else: :warning

    servers = dead_replicas |> Enum.map(&server_label/1) |> Enum.sort()

    {never, clocked} = Enum.split_with(dead_replicas, &is_nil(&1.app_last_heartbeat_at))

    oldest =
      clocked
      |> Enum.map(&DateTime.diff(now, &1.app_last_heartbeat_at, :second))
      |> Enum.max(fn -> 0 end)

    scope = if all_dead?, do: "ALL #{total}", else: "#{dead_count}/#{total}"

    cause =
      [
        clocked != [] && "in-VM heartbeat stale up to #{oldest}s",
        never != [] &&
          "app never reported, host probe reads " <>
            (never |> Enum.map(&Map.get(&1, :app_probe_status)) |> Enum.uniq() |> Enum.join("/"))
      ]
      |> Enum.filter(& &1)
      |> Enum.join("; ")

    %Finding{
      rule_module: __MODULE__,
      scope_key: project.slug,
      severity: severity,
      message:
        "#{project.slug}: #{scope} replica(s) kernel-up but app-dead " <>
          "(#{cause}) on #{Enum.join(servers, ", ")} — " <>
          "pump health masks a dead app; see app-heartbeat-stale.md",
      metadata: %{
        "project_slug" => project.slug,
        "dead_servers" => servers,
        "dead_count" => dead_count,
        "replica_count" => total,
        "all_replicas_dead" => all_dead?,
        "oldest_stale_seconds" => oldest,
        "never_reported_servers" => never |> Enum.map(&server_label/1) |> Enum.sort(),
        "recommended_action" =>
          "Reconciler self-heals (B-337 recreate); if it persists the self-heal is held/failing — see runbook app-heartbeat-stale.md."
      }
    }
  end

  defp server_label(%{metadata: %{"server_name" => name}}) when is_binary(name) and name != "", do: name

  defp server_label(%{server_id: id}), do: "server:#{id}"
  defp server_label(_), do: "server:?"

  defp paused_project_ids(intents) do
    intents
    |> Enum.filter(&Map.get(&1, :paused, false))
    |> MapSet.new(& &1.project_id)
  end

  # Projects with a swap open now or ended within the grace window — a brief
  # stale in-VM clock during the deploy's start_app→migrate→health_check is normal.
  # A deploy explains a dead app clock only for so long. B-2334, 2026-10-27:
  # other_app's new build crash-looped at boot; the reconciler retried and
  # rolled it back every ~3 min on both hosts for hours, so some swap was always
  # open or just ended, and a compute host's dead app stayed exempt for ~5 h. Past this
  # bound the app has been dead longer than any healthy deploy takes, so a swap
  # loop no longer hides it.
  # B-38: an app that never reported has no clock to bound the exemption by,
  # so a deploy in flight exempts it for as long as the deploy runs.
  defp deploy_exempt?(%{app_last_heartbeat_at: nil} = replica, in_deploy_ids, _now),
    do: MapSet.member?(in_deploy_ids, replica.project_id)

  defp deploy_exempt?(replica, in_deploy_ids, now) do
    MapSet.member?(in_deploy_ids, replica.project_id) and
      DateTime.diff(now, replica.app_last_heartbeat_at, :second) < @deploy_exempt_max_seconds
  end

  defp deploying_project_ids([], _now), do: MapSet.new()

  defp deploying_project_ids(dead, now) do
    cutoff = DateTime.shift(now, second: -@swap_grace_seconds)
    project_ids = dead |> Enum.map(& &1.project_id) |> Enum.uniq()

    query =
      Ash.Query.filter(
        SwapAttempt,
        project_id in ^project_ids and (is_nil(ended_at) or ended_at > ^cutoff)
      )

    case safe_read(query) do
      {:ok, attempts} -> MapSet.new(attempts, & &1.project_id)
      _ -> MapSet.new()
    end
  end
end

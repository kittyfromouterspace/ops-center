defmodule OpsCenter.Monitoring.Rules.AppNotServing do
  @moduledoc """
  B-87: **an HTTP app has stopped answering although its VM is up** and its
  in-VM heartbeat is fresh or was never sent.

  ## The gap this closes

  `AppHeartbeatStale` judges the in-VM heartbeat, and a fresh heartbeat is never
  dead there. That holds for an app that sends the heartbeat from inside its own
  server process. It does not hold for the runtimes that send it from a separate
  loop (PHP, Node): the web server can be gone while the loop keeps reporting.
  A site that sends no heartbeat at all is judged there only on a host probe of
  `no_ip` or `http_error` (B-38); a dead web server reads `unreachable`, which
  that rule leaves out because a worker without a listener reads the same way.

  `AllReplicasDown` sees the VM process only, `HAProxyDown` needs the external
  prober, and `HaproxyBackendStale` fires only when every replica is out and
  describes a routing fault. So one replica that stops serving was silent.

  ## Signal

  The host agent asks each local VM's app for `/health` every 30 s on the VM's
  own port and reports the answer on the pump heartbeat
  (`ReplicaState.app_probe_status`, `app_probe_at`). This rule reads that, for
  placements that serve HTTP (`Placements.http_serving?/3`), so workers stay
  quiet.

  ## Fires when

  For a project that is not paused and not deploying, a replica:

    * is up: pump `health == :ok` with a heartbeat at most `#{120}s` old;
    * serves HTTP;
    * has a current host probe reading of `unreachable`, `http_error` or
      `no_ip`;
    * is not already `AppHeartbeatStale`'s case: its in-VM heartbeat is fresh,
      or it never sent one and the probe reads `unreachable`.

  One finding per project.

  ## Quiet by design

    * **Paused project**, and a project with a swap open or ended less than
      #{div(300, 60)} minutes ago: a starting app does not answer yet.
    * **`http_error` with a custom health path**: the host asks `/health` only,
      so a 404 there says nothing about an app whose health path is elsewhere.
    * **No current reading** (older host agent, prober off or wedged): not
      judged. `AppProbeStale` covers a prober that went quiet.

  ## Always a warning, notified after a grace

  `ReplicaState` holds only the latest reading, so this rule cannot tell a
  restart of a few seconds from an outage. A `:critical` finding notifies at
  once; a config change on a single-replica project would then announce itself
  every time. The finding is `:warning` and `notify_grace_seconds/0` holds the
  notification for #{180} s: it is on the board at once and is announced only
  when it is still there three minutes later. The message says "ALL" when no
  replica answers.
  """

  use OpsCenter.Monitoring.Rule

  alias OpsCenter.ControlPlane.Placements
  alias OpsCenter.Domain.AppReachability
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Monitoring.Finding

  require Ash.Query

  @negative ~w(unreachable http_error no_ip)
  # A replica counts as up only with a pump heartbeat this recent.
  @pump_fresh_seconds 120
  # Same bound as AppHeartbeatStale: past it the stale clock is that rule's case.
  @heartbeat_fresh_seconds 300
  # A swap open now or ended this recently explains an app that does not answer.
  @swap_grace_seconds 300
  # The path Fusebox.AppLivenessProbe asks.
  @host_probe_path "/health"

  @impl true
  def remediation,
    do: %{
      owner: :gap,
      action: nil,
      note:
        "The reconciler recreates only on a dead in-VM heartbeat; a silent HTTP server behind a live one has no self-heal."
    }

  @impl true
  def runbook_path, do: "app-not-serving.md"

  @impl true
  def route, do: :notify

  @impl true
  def shadow_until, do: nil

  @impl true
  def slo_id, do: "A"

  @impl true
  def notify_grace_seconds, do: 180

  @impl true
  def remediation_hint do
    "The host probe gets no healthy answer from this app's HTTP port although the VM is up. " <>
      "Read the app's logs (get_logs / get_vm_logs) for the web server, then restart the " <>
      "process or recycle the VM. If the app answers on its own port from the host, check " <>
      "the PORT in its env and the health path. See runbook app-not-serving.md."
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

      bad =
        replicas
        |> Enum.filter(&not_serving?(&1, now))
        |> Enum.filter(fn replica ->
          project = Map.get(project_by_id, replica.project_id)

          is_map(project) and probe_applies?(replica, project) and
            http_serving?(project, replica, server_name_by_id)
        end)

      paused_ids =
        intents |> Enum.filter(&Map.get(&1, :paused, false)) |> MapSet.new(& &1.project_id)

      findings(
        bad,
        Enum.frequencies_by(replicas, & &1.project_id),
        project_by_id,
        paused_ids,
        deploying_project_ids(bad, now)
      )
    else
      _ -> []
    end
  end

  @doc """
  Pure: is this replica up, with a current negative host probe reading, in a
  state `AppHeartbeatStale` does not already own? Says nothing about whether
  the placement serves HTTP; `evaluate/0` asks that separately.
  """
  def not_serving?(replica, now) do
    replica.health == :ok and
      fresh?(replica.last_heartbeat_at, now, @pump_fresh_seconds) and
      Map.get(replica, :app_probe_status) in @negative and
      fresh?(Map.get(replica, :app_probe_at), now, AppReachability.probe_fresh_seconds()) and
      not heartbeat_rule_owns?(replica, now)
  end

  @doc """
  Pure: does the reading say something about THIS project's app? The host asks
  `#{@host_probe_path}`; an `http_error` for a project whose health path is
  elsewhere is most likely a 404 from a healthy app.
  """
  def probe_applies?(%{app_probe_status: "http_error"}, project),
    do: Map.get(project, :health_path) in [nil, @host_probe_path]

  def probe_applies?(_replica, _project), do: true

  @doc """
  Pure: at most one finding per known project that is neither paused nor
  deploying. `total_by_pid` is the project's replica count, for the "1/2" and
  "ALL 2" wording.
  """
  def findings(bad, total_by_pid, project_by_id, paused_ids, deploying_ids) do
    bad
    |> Enum.reject(&(MapSet.member?(paused_ids, &1.project_id) or MapSet.member?(deploying_ids, &1.project_id)))
    |> Enum.group_by(& &1.project_id)
    |> Enum.flat_map(fn {project_id, replicas} ->
      case Map.get(project_by_id, project_id) do
        nil ->
          []

        project ->
          [build_finding(project, replicas, Map.get(total_by_pid, project_id, length(replicas)))]
      end
    end)
  end

  # A stale in-VM clock, or a missing one with no_ip / http_error (B-38), is
  # AppHeartbeatStale's finding. One alert per condition.
  defp heartbeat_rule_owns?(%{app_last_heartbeat_at: %DateTime{} = at}, now),
    do: not fresh?(at, now, @heartbeat_fresh_seconds)

  defp heartbeat_rule_owns?(replica, _now), do: Map.get(replica, :app_probe_status) != "unreachable"

  defp http_serving?(project, replica, server_name_by_id) do
    case Map.get(server_name_by_id, replica.server_id) do
      name when is_binary(name) ->
        Placements.http_serving?(project, name, Map.get(replica, :placement_name) || "default")

      _ ->
        project.health_check_strategy in [:http, "http"]
    end
  rescue
    _ -> project.health_check_strategy in [:http, "http"]
  end

  defp build_finding(project, replicas, total) do
    count = length(replicas)
    all? = count >= total and total > 0
    scope = if all?, do: "ALL #{total}", else: "#{count}/#{total}"
    servers = replicas |> Enum.map(&server_label/1) |> Enum.sort()
    readings = replicas |> Enum.map(& &1.app_probe_status) |> Enum.uniq() |> Enum.sort()

    %Finding{
      rule_module: __MODULE__,
      scope_key: project.slug,
      severity: :warning,
      message:
        "#{project.slug}: #{scope} replica(s) up but the app does not answer HTTP " <>
          "(host probe reads #{Enum.join(readings, "/")}) on #{Enum.join(servers, ", ")}; " <>
          "see app-not-serving.md",
      metadata: %{
        "project_slug" => project.slug,
        "servers" => servers,
        "not_serving_count" => count,
        "replica_count" => total,
        "all_replicas" => all?,
        "probe_readings" => readings
      }
    }
  end

  defp server_label(%{metadata: %{"server_name" => name}}) when is_binary(name) and name != "", do: name

  defp server_label(%{server_id: id}), do: "server:#{id}"

  defp deploying_project_ids([], _now), do: MapSet.new()

  defp deploying_project_ids(bad, now) do
    cutoff = DateTime.shift(now, second: -@swap_grace_seconds)
    project_ids = bad |> Enum.map(& &1.project_id) |> Enum.uniq()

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

  defp fresh?(%DateTime{} = at, now, within_s), do: DateTime.diff(now, at, :second) <= within_s
  defp fresh?(_, _now, _within_s), do: false
end

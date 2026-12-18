defmodule OpsCenter.Monitoring.ProjectMonitor do
  @moduledoc """
  Per-project monitoring agent (B-023).

  One GenServer per active project, started under a DynamicSupervisor.
  Subscribes to telemetry events scoped to its project and evaluates
  per-project alert rules reactively (sub-second latency) rather than
  waiting for the next 60-second `MonitoringTick`.

  ## State

    * `project_id` — the project this monitor is responsible for
    * `project_slug` — cached slug for logging/filtering
    * `last_health` — map of `server_name => %{status:, timestamp:}` for
      the last 30 minutes of health checks, used by rules that need
      recent-history context without round-tripping through `SliWindow`

  ## Lifecycle

    * Started by `Monitoring.ProjectMonitors` DynamicSupervisor on boot
      (one per active project) and when a new project is created via
      Ash `after_action`.
    * Stopped when a project is deleted.
    * Crashes are isolated — a crash in project A's monitor does not
      affect project B's monitor or the `MonitoringTick`.
  """

  use GenServer

  alias OpsCenter.Monitoring

  require Logger

  # How many recent health results to keep per server
  @max_health_history 50

  # Periodic evaluation tick (defense-in-depth alongside reactive events)
  @tick_ms 30_000

  @doc """
  Start under a DynamicSupervisor. Takes a `{project_id, project_slug}` tuple to
  match the `{__MODULE__, {project_id, project_slug}}` child spec in
  `start_child/2` — the `{Module, arg}` form invokes `start_link/1` with that
  single arg. (Was `start_link/2`, so the supervisor's `start_link/1` call was
  `:undef` and every per-project monitor silently failed to start — B-635.)
  """
  def start_link({project_id, _project_slug} = init_arg) do
    GenServer.start_link(__MODULE__, init_arg, name: via_tuple(project_id))
  end

  @doc "Stop the monitor for a project."
  def stop(project_id) do
    case GenServer.whereis(via_tuple(project_id)) do
      nil -> :ok
      pid -> DynamicSupervisor.terminate_child(Monitoring.ProjectMonitors, pid)
    end
  end

  @doc "Start monitors for all active projects. Called at boot."
  def start_all do
    # Retry a few times — the Ecto repo might not be fully registered
    # in the ETS registry yet when this is called during boot.
    start_all(5)
  end

  # B-1466 (OTP-01): the result is now a value, not just a log line — the
  # supervised MonitorBootstrap can distinguish "started" from "gave up" and
  # retry observably, instead of a failure silently reading as done.
  defp start_all(0), do: {:error, :infrastructure_not_ready}

  defp start_all(retries_left) do
    case Ash.read(OpsCenter.Domain.Project, authorize?: false) do
      {:ok, projects} ->
        Enum.each(projects, fn project ->
          start_child(project.id, project.slug)
        end)

        Logger.info("ProjectMonitor: started #{length(projects)} monitor(s)")
        :ok

      {:error, reason} ->
        Logger.warning("ProjectMonitor: cannot list projects: #{inspect(reason)}")
        {:error, {:project_list_failed, reason}}
    end
  rescue
    _ ->
      retry_project_monitor(retries_left)
  catch
    :exit, _ ->
      retry_project_monitor(retries_left)
  end

  defp retry_project_monitor(retries_left) do
    Logger.warning("ProjectMonitor: infrastructure not ready yet, retrying (#{retries_left - 1} left)")

    Process.sleep(1000)
    start_all(retries_left - 1)
  end

  @doc "Start a single monitor. Idempotent."
  def start_child(project_id, project_slug) do
    spec =
      Supervisor.child_spec(
        {__MODULE__, {project_id, project_slug}},
        id: {:project_monitor, project_id}
      )

    case DynamicSupervisor.start_child(Monitoring.ProjectMonitors, spec) do
      {:ok, _pid} ->
        Logger.debug("ProjectMonitor: started for project=#{project_slug}")
        :ok

      {:ok, _pid, _info} ->
        Logger.debug("ProjectMonitor: started for project=#{project_slug}")
        :ok

      {:error, {:already_started, _pid}} ->
        :ok

      {:error, reason} ->
        Logger.warning("ProjectMonitor: failed to start for #{project_slug}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # --- GenServer ---

  @impl true
  def init({project_id, project_slug}) do
    # Subscribe to telemetry via PubSub
    Phoenix.PubSub.subscribe(OpsCenter.PubSub, "monitoring:telemetry")

    # Periodic tick as defense-in-depth
    schedule_tick()

    Logger.debug("ProjectMonitor: init project=#{project_slug}")

    {:ok,
     %{
       project_id: project_id,
       project_slug: project_slug,
       last_health: %{}
     }}
  end

  @impl true
  def handle_info(:tick, state) do
    schedule_tick()
    evaluate_and_dispatch(state)
    {:noreply, state}
  end

  @impl true
  def handle_info({:telemetry_event, [:ops_center, :health_check, :checked], measurements, metadata}, state) do
    # Only act on events for this project
    event_project_id = metadata[:project_id] || metadata["project_id"]

    if event_project_id == state.project_id do
      server_name = metadata[:server_name] || metadata["server_name"] || "unknown"
      status = metadata[:status] || metadata["status"] || :unknown

      state =
        update_last_health(state, server_name, %{
          status: status,
          response_time_ms: measurements[:response_time_ms] || measurements["response_time_ms"] || 0,
          timestamp: metadata[:emitted_at] || metadata["emitted_at"] || DateTime.utc_now()
        })

      evaluate_and_dispatch(state)
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  # Ignore other telemetry events (not health-check)
  @impl true
  def handle_info({:telemetry_event, _event, _measurements, _metadata}, state) do
    {:noreply, state}
  end

  @doc """
  Rules whose alerts this monitor must never resolve (B-1415).

  Public so the invariant is testable: everything except the per-project rules
  it actually evaluates.
  """
  @spec resolution_skip_list() :: [module()]
  def resolution_skip_list do
    Monitoring.Registry.cross_project_rules() ++ Monitoring.Registry.job_fired_rules()
  end

  # --- Internals ---

  defp evaluate_and_dispatch(state) do
    findings = Monitoring.evaluate_for_project(state.project_id, state.project_slug)

    if findings != [] do
      Logger.debug("ProjectMonitor: #{state.project_slug} — #{length(findings)} finding(s)")

      # B-1415: ProjectMonitor evaluates ONLY the per-project rules, for ONE
      # project, but `dispatch/2` resolves by absence against the fleet-wide
      # active-alert set. Without a skip list every unrelated alert — every
      # other project's, and every cross-project rule's — is absent from
      # `findings` and gets resolved. `dispatch_findings/1`'s docstring names
      # this exact mistake: "Calling dispatch/1 with a partial list would
      # incorrectly resolve alerts the caller never evaluated."
      #
      # For rules that re-evaluate on the 60s MonitoringTick this only showed
      # up as a flap. For job-fired rules it was blindness: DepVulnerable's
      # `evaluate/0` returns [] by design, and its only re-fire paths are the
      # daily DependencyFreshnessCheck and a new build — so a single wipe hid
      # every advisory for up to 24h. On 2026-09-07 that resolved all 99
      # dep_vulnerable alerts inside one minute, half an hour before the only
      # real fix had even finished building.
      #
      # MonitoringTick already passes the job-fired exclusion; this is the
      # missing half of that parity.
      Monitoring.dispatch(findings, skip_resolution_for: resolution_skip_list())
    end
  rescue
    e ->
      Logger.warning("ProjectMonitor: evaluate crashed for #{state.project_slug}: #{Exception.message(e)}")
  end

  defp update_last_health(state, server_name, entry) do
    server_entries = Map.get(state.last_health, server_name, [])
    updated = Enum.take([entry | server_entries], @max_health_history)

    %{state | last_health: Map.put(state.last_health, server_name, updated)}
  end

  defp schedule_tick do
    Process.send_after(self(), :tick, @tick_ms)
  end

  defp via_tuple(project_id) do
    {:via, Registry, {OpsCenter.Monitoring.AgentRegistry, {:project_monitor, project_id}}}
  end
end

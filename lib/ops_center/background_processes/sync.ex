defmodule OpsCenter.BackgroundProcesses.Sync do
  @moduledoc """
  B-46: reconcile declared background processes with what the guests run.

  Once a minute on the Oban peer leader, and right after any change through
  `OpsCenter.Domain.ProcessControl`, for every project with processes:

  1. Place `replicas: :one` processes (`OpsCenter.BackgroundProcesses.decide_one/4`).
     Before moving one off a server that no longer serves, the old server must
     prove it stopped there: its project VM is gone, or the host agent applied
     a spec without it and reports no instance. An unreachable host keeps the
     assignment (and the down alert fires): at most one runner.
  2. For each serving replica, read the guest supervisor's state through the
     host agent and record it (`BackgroundProcessState`), then apply the spec
     when its hash differs or the supervisor is not running (a fresh VM after
     a swap or recycle).

  The host agent is reached through `host_module/0` (`OpsCenter.BackgroundProcesses.HostRPC`
  in production), so tests run without a fleet.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 20, states: [:available, :scheduled]]

  alias OpsCenter.BackgroundProcesses
  alias OpsCenter.Domain.BackgroundProcess
  alias OpsCenter.Domain.BackgroundProcessState
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server

  require Logger

  @fresh_heartbeat_s 90

  @impl Oban.Worker
  def timeout(_job), do: 120_000

  @impl Oban.Worker
  def perform(_job) do
    run(DateTime.utc_now())
    :ok
  end

  @doc "Enqueue a sync now (after an operator change). No-op when disabled in config."
  @spec enqueue() :: :ok
  def enqueue do
    if Application.get_env(:ops_center, :background_process_sync_on_change, true) do
      _ = Oban.insert(new(%{}))
    end

    :ok
  end

  @doc false
  def host_module, do: Application.get_env(:ops_center, :background_process_host, OpsCenter.BackgroundProcesses.HostRPC)

  @doc "One pass over every project that declares processes. Public for tests."
  @spec run(DateTime.t()) :: :ok
  def run(now) do
    all = BackgroundProcess.all_active!(authorize?: false)

    all
    |> Enum.group_by(& &1.project_id)
    |> Enum.each(fn {project_id, procs} ->
      try do
        sync_project(project_id, procs, now)
      rescue
        e ->
          Logger.error("BackgroundProcesses.Sync failed project_id=#{project_id}: #{Exception.message(e)}")
      end
    end)

    prune_orphans(all)
    :ok
  end

  defp sync_project(project_id, procs, now) do
    project = Ash.get!(Project, project_id, authorize?: false)
    host = host_module()
    servers = servers_by_id()
    replicas = serving_replicas(project, servers, now)
    serving = Map.keys(replicas)
    targets = List.wrap(project.target_servers)

    procs = Enum.map(procs, &place_one(&1, procs, project, serving, targets, host))

    existing =
      project.id
      |> BackgroundProcessState.for_project!(authorize?: false)
      |> Map.new(&{{&1.server_name, &1.process_name}, &1})

    Enum.each(replicas, fn {server, replica} ->
      spec = BackgroundProcesses.spec_for(procs, server, replica.observed_config_hash)

      case host.state(server, project.slug, replica.vm_name) do
        {:ok, state} ->
          {state, apply_error} =
            if state.supervisor != :up or state.hash != spec.hash,
              do: apply_and_reread(host, server, project.slug, replica.vm_name, spec, state),
              else: {state, nil}

          record(project, server, replica.vm_name, procs, spec, state, apply_error, existing, now)

        {:error, reason} ->
          record_unreachable(
            project,
            server,
            replica.vm_name,
            procs,
            spec,
            bounded(reason),
            existing,
            now
          )
      end
    end)

    # Rows of servers that left the project, or of processes no longer declared.
    names = MapSet.new(procs, & &1.name)

    Enum.each(existing, fn {{server, name}, row} ->
      if !(server in targets and MapSet.member?(names, name)),
        do: Ash.destroy!(row, authorize?: false)
    end)
  end

  # Record what the guest runs after the apply, not before it.
  defp apply_and_reread(host, server, slug, vm, spec, before) do
    case host.apply(server, slug, vm, spec) do
      :ok ->
        case host.state(server, slug, vm) do
          {:ok, after_} -> {after_, nil}
          {:error, reason} -> {before, "state after apply unreadable: " <> bounded(reason)}
        end

      {:error, reason} ->
        {before, "apply failed: " <> bounded(reason)}
    end
  end

  defp place_one(%{replicas: :one} = proc, all, project, serving, targets, host) do
    confirm = fn server -> confirm_stopped(project, proc, all, server, host) end

    case BackgroundProcesses.decide_one(proc, serving, targets, confirm) do
      :keep ->
        proc

      {:assign, server} ->
        Logger.info(
          "BackgroundProcesses: #{project.slug}/#{proc.name} (replicas: one) #{proc.assigned_server || "-"} -> #{server || "-"}"
        )

        Ash.update!(proc, %{assigned_server: server}, action: :assign, authorize?: false)
    end
  end

  defp place_one(proc, _all, _project, _serving, _targets, _host), do: proc

  # The assigned server no longer serves. The process may move only when it
  # provably does not run there.
  defp confirm_stopped(project, proc, all, server, host) do
    stop_there(project, proc, all, server, host)
  end

  defp stop_there(project, proc, all, server, host) do
    with {:ok, vm} <- host.vm_name(server, project.slug),
         {:ok, %{instances: inst}} <- host.state(server, project.slug, vm) do
      if Enum.any?(inst, &(&1.name == proc.name)) do
        # Ask the host to run everything there except this process (the
        # others keep running), then check again.
        rest = Enum.reject(all, &(&1.id == proc.id))
        without = BackgroundProcesses.spec_for(rest, server, nil)
        _ = host.apply(server, project.slug, vm, without)

        case host.state(server, project.slug, vm) do
          {:ok, %{instances: after_}} ->
            if Enum.any?(after_, &(&1.name == proc.name)), do: :running, else: :stopped

          _ ->
            :unreachable
        end
      else
        :stopped
      end
    else
      {:error, :no_vm} -> :stopped
      _ -> :unreachable
    end
  end

  defp record(project, server, vm, procs, spec, state, apply_error, existing, now) do
    by_name = Enum.group_by(state.instances, & &1.name)
    in_spec = MapSet.new(spec.processes, & &1.name)

    Enum.each(procs, fn p ->
      inst = Map.get(by_name, p.name, [])
      desired = if MapSet.member?(in_spec, p.name), do: p.processes, else: 0
      running = Enum.count(inst, & &1.running)
      last = Enum.max_by(inst, &(&1.last_exit_at || 0), fn -> nil end)

      write(project, server, p.name, existing, now, %{
        vm_name: vm,
        supervisor: state.supervisor,
        desired: desired,
        running: running,
        restarts: Enum.sum(Enum.map(inst, & &1.restarts)),
        failed: Enum.sum(Enum.map(inst, & &1.failed)),
        last_exit: last && last.last_exit,
        last_exit_at: last && unix(last.last_exit_at),
        flapping: Enum.any?(inst, & &1.flapping),
        spec_hash: state.hash,
        reported_at: now,
        error: apply_error
      })
    end)
  end

  defp record_unreachable(project, server, vm, procs, spec, reason, existing, now) do
    in_spec = MapSet.new(spec.processes, & &1.name)

    Enum.each(procs, fn p ->
      prev = Map.get(existing, {server, p.name})

      write(project, server, p.name, existing, now, %{
        vm_name: vm,
        supervisor: :unreachable,
        desired: if(MapSet.member?(in_spec, p.name), do: p.processes, else: 0),
        running: (prev && prev.running) || 0,
        restarts: (prev && prev.restarts) || 0,
        failed: (prev && prev.failed) || 0,
        last_exit: prev && prev.last_exit,
        last_exit_at: prev && prev.last_exit_at,
        flapping: (prev && prev.flapping) || false,
        spec_hash: prev && prev.spec_hash,
        reported_at: prev && prev.reported_at,
        error: reason
      })
    end)
  end

  defp write(project, server, name, existing, now, attrs) do
    prev = Map.get(existing, {server, name})
    healthy? = attrs.supervisor == :up and attrs.running >= attrs.desired and is_nil(attrs.error)

    degraded_since =
      cond do
        healthy? -> nil
        prev && prev.degraded_since -> prev.degraded_since
        true -> now
      end

    BackgroundProcessState.record!(
      Map.merge(attrs, %{
        project_id: project.id,
        server_name: server,
        process_name: name,
        degraded_since: degraded_since
      }),
      authorize?: false
    )
  end

  defp serving_replicas(project, servers, now) do
    project.id
    |> ReplicaState.for_project!(authorize?: false)
    |> Enum.filter(fn r ->
      r.health == :ok and is_binary(r.vm_name) and r.vm_name != "" and
        r.last_heartbeat_at != nil and
        DateTime.diff(now, r.last_heartbeat_at) <= @fresh_heartbeat_s and
        Map.has_key?(servers, r.server_id)
    end)
    |> Enum.filter(&(servers[&1.server_id] in List.wrap(project.target_servers)))
    |> Map.new(&{servers[&1.server_id], &1})
  end

  defp servers_by_id do
    Server |> Ash.read!(authorize?: false) |> Map.new(&{&1.id, &1.name})
  end

  # State rows of processes no longer declared (also when a project's last one went).
  defp prune_orphans(all) do
    declared = MapSet.new(all, &{&1.project_id, &1.name})

    [authorize?: false]
    |> BackgroundProcessState.all_states!()
    |> Enum.reject(&MapSet.member?(declared, {&1.project_id, &1.process_name}))
    |> Enum.each(&Ash.destroy!(&1, authorize?: false))
  end

  defp unix(nil), do: nil
  defp unix(s) when is_integer(s), do: s |> DateTime.from_unix!() |> DateTime.add(0, :microsecond)

  defp bounded(reason), do: reason |> inspect() |> String.slice(0, 300)
end

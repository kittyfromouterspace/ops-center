defmodule OpsCenter.Domain.ProcessControl do
  @moduledoc """
  B-46: the operator surface for declared background processes (MCP tools and
  the project page's PROCESSES tab).

  Admin only. Every change writes a typed `OperatorAction` row
  (`process_set`, `process_delete`, `process_restart`, `process_pause`,
  `process_resume`) with the actor, because the MCP call log records argument
  keys, not values. A change takes effect at the next
  `OpsCenter.BackgroundProcesses.Sync`, which each change queues at once.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.BackgroundProcesses
  alias OpsCenter.BackgroundProcesses.Sync
  alias OpsCenter.Domain.BackgroundProcess
  alias OpsCenter.Domain.BackgroundProcessState
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.Project

  require Ash.Query

  @optional [
    :run_user,
    :working_dir,
    :processes,
    :replicas,
    :start_seconds,
    :stop_seconds,
    :stop_signal,
    :paused
  ]

  actions do
    action :list_processes, :string do
      description "List a project's background processes: command, instances per replica, where they run, and the latest state per server (running/declared, restarts, failures, flapping)."
      argument :project, :string, allow_nil?: false, description: "Project slug."

      run fn input, _ ->
        with({:ok, p} <- project(input.arguments.project), do: {:ok, list(p)})
      end
    end

    action :set_process, :string do
      description "Create or update a background process by name. Give argv (a list, never a shell string) or queue_worker (Laravel queue:work fields). Optional fields keep their current value on update."

      argument :project, :string, allow_nil?: false

      argument :name, :string,
        allow_nil?: false,
        description: "e.g. queue-default, horizon, websockets."

      argument :argv, {:array, :string}, description: ~s(The command as a list, e.g. ["php", "artisan", "horizon"].)

      argument :queue_worker, :map,
        description:
          "Instead of argv: Laravel queue:work fields connection, queue, backoff, sleep, rest, timeout, tries, memory, max_time, max_jobs, force, and wrapper (a command put in front)."

      argument :run_user, :string, description: "User to run as; empty = the app's user. root is refused."

      argument :working_dir, :string, description: "Default /opt/app."
      argument :processes, :integer, description: "Instances per replica, 1-16 (default 1)."

      argument :replicas, :string,
        constraints: [match: ~r/\A(all|one)\z/],
        description: "all (default) or one (one replica fleet-wide)."

      argument :start_seconds, :integer, description: "Minimum runtime counted as a successful start, 0-300 (default 1)."

      argument :stop_seconds, :integer,
        description: "Grace after the stop signal before SIGKILL, 1-3600 (default 30). Must exceed the longest job."

      argument :stop_signal, :string,
        constraints: [match: ~r/\A(TERM|INT|QUIT|HUP|USR1|USR2)\z/],
        description: "Default TERM."

      argument :paused, :boolean

      run fn input, ctx -> set_process(input.arguments, ctx.actor) end
    end

    action :delete_process, :string do
      description "Delete a background process; the replicas stop it gracefully at the next sync."
      argument :project, :string, allow_nil?: false
      argument :process, :string, allow_nil?: false

      run fn input, ctx ->
        with {:ok, p} <- project(input.arguments.project),
             {:ok, bp} <- process(p, input.arguments.process) do
          audited(p, :process_delete, "process #{bp.name}: delete", ctx.actor, fn ->
            Ash.destroy!(bp, authorize?: false)
            Sync.enqueue()
            {:ok, "#{p.slug}: process #{bp.name} deleted; replicas stop it within a minute"}
          end)
        end
      end
    end

    action :restart_process, :string do
      description "Restart a background process gracefully on every replica that runs it (stop signal, stop seconds, then start)."
      argument :project, :string, allow_nil?: false
      argument :process, :string, allow_nil?: false

      run fn input, ctx ->
        with {:ok, p} <- project(input.arguments.project),
             {:ok, bp} <- process(p, input.arguments.process) do
          audited(p, :process_restart, "process #{bp.name}: restart", ctx.actor, fn ->
            Ash.update!(bp, %{}, action: :bump_gen, authorize?: false)
            Sync.enqueue()
            {:ok, "#{p.slug}: process #{bp.name} restarts within a minute; see list_processes"}
          end)
        end
      end
    end

    action :pause_process, :string do
      description "Stop a background process on every replica (gracefully) and keep it stopped until resumed."
      argument :project, :string, allow_nil?: false
      argument :process, :string, allow_nil?: false
      run fn input, ctx -> set_paused(input.arguments, true, ctx.actor) end
    end

    action :resume_process, :string do
      description "Start a paused background process again."
      argument :project, :string, allow_nil?: false
      argument :process, :string, allow_nil?: false
      run fn input, ctx -> set_paused(input.arguments, false, ctx.actor) end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  # --- set ----------------------------------------------------------------------

  defp set_process(args, actor) do
    with {:ok, p} <- project(args.project),
         {:ok, argv, timeout} <- argv(args) do
      existing = find(p, args.name)
      attrs = attrs(args, existing)
      argv = argv || (existing && existing.argv)

      audited(p, :process_set, "process #{args.name}: #{summary(argv)}", actor, fn ->
        case BackgroundProcess.upsert(
               Map.merge(attrs, %{project_id: p.id, name: args.name, argv: argv}),
               authorize?: false
             ) do
          {:ok, bp} ->
            Sync.enqueue()
            {:ok, describe_set(p, bp, existing, timeout)}

          {:error, e} ->
            {:error, "set_process refused: #{Exception.message(e)}"}
        end
      end)
    end
  end

  defp argv(%{argv: argv, queue_worker: qw}) when is_list(argv) and is_map(qw),
    do: {:error, "set_process refused: give argv or queue_worker, not both"}

  defp argv(%{queue_worker: qw}) when is_map(qw) do
    case BackgroundProcesses.queue_worker_argv(qw) do
      {:ok, argv} -> {:ok, argv, BackgroundProcesses.queue_worker_timeout(qw)}
      {:error, msg} -> {:error, "set_process refused: #{msg}"}
    end
  end

  defp argv(%{argv: argv}) when is_list(argv), do: {:ok, argv, nil}
  defp argv(_), do: {:ok, nil, nil}

  defp attrs(args, existing) do
    given =
      for f <- @optional,
          Map.has_key?(args, f),
          v = Map.get(args, f),
          not is_nil(v),
          into: %{},
          do: {f, cast(f, v)}

    kept = if existing, do: Map.take(existing, @optional), else: %{}
    Map.merge(kept, given)
  end

  defp cast(:replicas, v), do: String.to_existing_atom(v)
  defp cast(:stop_signal, v), do: String.to_existing_atom(v)
  defp cast(:run_user, ""), do: nil
  defp cast(_f, v), do: v

  defp describe_set(p, bp, existing, timeout) do
    verb = if existing, do: "updated", else: "created"

    where =
      case bp.replicas do
        :all -> "on every replica"
        :one -> "on one replica (#{bp.assigned_server || "placed at the next sync"})"
      end

    [
      "#{p.slug}: process #{bp.name} #{verb}: #{summary(bp.argv)}, #{bp.processes} instance(s) #{where}; " <>
        "start_seconds #{bp.start_seconds}, stop #{bp.stop_signal} with #{bp.stop_seconds}s grace#{if bp.paused, do: "; PAUSED", else: ""}.",
      timeout_warning(timeout, bp.stop_seconds)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  @doc false
  # Laravel's queue:work finishes the current job on SIGTERM; a job still
  # running when stop_seconds ends is killed and retried later.
  def timeout_warning(timeout, stop_seconds) when is_integer(timeout) and timeout >= stop_seconds,
    do:
      "WARNING: the job timeout (#{timeout}s) is not below stop_seconds (#{stop_seconds}s): a job still running at a stop " <>
        "is killed and retried. Set stop_seconds above the longest job, e.g. #{timeout + 15}."

  def timeout_warning(_, _), do: nil

  defp summary(nil), do: "(no command)"
  defp summary(argv), do: argv |> Enum.join(" ") |> String.slice(0, 200)

  defp set_paused(args, paused, actor) do
    with {:ok, p} <- project(args.project),
         {:ok, bp} <- process(p, args.process) do
      type = if paused, do: :process_pause, else: :process_resume

      audited(
        p,
        type,
        "process #{bp.name}: #{if paused, do: "pause", else: "resume"}",
        actor,
        fn ->
          Ash.update!(bp, %{paused: paused}, action: :update, authorize?: false)
          Sync.enqueue()
          {:ok, "#{p.slug}: process #{bp.name} #{if paused, do: "paused", else: "resumed"}"}
        end
      )
    end
  end

  # --- read ---------------------------------------------------------------------

  defp list(p) do
    case BackgroundProcess.for_project!(p.id, authorize?: false) do
      [] ->
        "#{p.slug}: no background processes. Add one with set_process."

      procs ->
        states =
          p.id
          |> BackgroundProcessState.for_project!(authorize?: false)
          |> Enum.group_by(& &1.process_name)

        lines =
          Enum.flat_map(procs, fn bp ->
            head =
              "- #{bp.name}: #{summary(bp.argv)}; #{bp.processes}x #{if bp.replicas == :one, do: "on one replica (#{bp.assigned_server || "unplaced"})", else: "per replica"}" <>
                if(bp.paused, do: " [PAUSED]", else: "")

            rows =
              Enum.map(Map.get(states, bp.name, []), fn s ->
                "    #{s.server_name}: #{s.running}/#{s.desired} running, supervisor #{s.supervisor}, restarts #{s.restarts}, failed #{s.failed}" <>
                  if(s.flapping, do: ", FLAPPING", else: "") <>
                  if(s.last_exit, do: ", last exit #{s.last_exit}", else: "") <>
                  if(s.error, do: " — #{s.error}", else: "")
              end)

            [head | rows]
          end)

        Enum.join(["#{p.slug}: #{length(procs)} background process(es)" | lines], "\n")
    end
  end

  # --- helpers ------------------------------------------------------------------

  defp project(slug) do
    case Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one(authorize?: false) do
      {:ok, %Project{} = p} -> {:ok, p}
      _ -> {:error, "no project with slug #{inspect(slug)}"}
    end
  end

  defp find(p, name) do
    p.id |> BackgroundProcess.for_project!(authorize?: false) |> Enum.find(&(&1.name == name))
  end

  defp process(p, name) do
    case find(p, name) do
      nil -> {:error, "#{p.slug} has no background process #{inspect(name)} (list_processes)"}
      bp -> {:ok, bp}
    end
  end

  defp audited(project, type, reason, actor, fun) do
    row =
      OperatorAction.record!(type, project.id, nil, nil, reason, actor && Map.get(actor, :id), authorize?: false)

    result =
      try do
        fun.()
      rescue
        e -> {:error, Exception.message(e)}
      end

    {outcome, detail} =
      case result do
        {:ok, msg} -> {:ok, msg}
        {:error, msg} -> {:error, to_string(msg)}
      end

    _ =
      OperatorAction.update_outcome(row, outcome, String.slice(detail, 0, 500), authorize?: false)

    result
  end
end

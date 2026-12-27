defmodule OpsCenter.Domain.CronControl do
  @moduledoc """
  B-21: the operator surface for project crons (MCP tools and the project
  page). Manual crons are declared here; crons from an app's
  `.opscenter/cron.yml` (B-43, `source: :file`) are refused by `set_cron` and
  `delete_cron` and change only through that file.

  Admin only. Every change writes a typed `OperatorAction` row (`cron_set`,
  `cron_delete`, `cron_pause`, `cron_resume`, `cron_run_now`) with the actor,
  because the MCP call log records argument keys, not values.

  B-42: `kind: "checkin"` declares a job the app schedules and runs itself;
  OpsCenter only watches its check-ins (no path, no secret, no run now).

  The trigger secret is never handled here: `secret_env` names one of the
  project's bindings, and `set_cron` only warns when that binding is missing
  or inactive.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Crons.Schedule
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronRun
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.Project
  alias OpsCenter.Infrastructure.HAProxyConfigSync
  alias OpsCenter.Jobs.CronRunner

  require Ash.Query

  @optional [
    :kind,
    :path,
    :command,
    :timezone,
    :method,
    :secret_env,
    :auth_header,
    :timeout_s,
    :overlap,
    :catch_up,
    :catch_up_window_s,
    :retry,
    :paused,
    :public,
    :grace_s,
    :alert_on_skip
  ]

  actions do
    action :list_crons, :string do
      description "List a project's crons: schedule, time zone, path, next run, last run and its status."
      argument :project, :string, allow_nil?: false, description: "Project slug."

      run fn input, _ ->
        with({:ok, p} <- project(input.arguments.project), do: {:ok, list(p)})
      end
    end

    action :cron_runs, :string do
      description "Recent runs of one cron, newest first: slot, trigger, status, HTTP status, replica, duration, error."
      argument :project, :string, allow_nil?: false
      argument :cron, :string, allow_nil?: false, description: "Cron name."
      argument :limit, :integer, default: 20, constraints: [min: 1, max: 200]

      run fn input, _ ->
        with {:ok, p} <- project(input.arguments.project),
             {:ok, c} <- cron(p, input.arguments.cron) do
          {:ok, runs(c, input.arguments.limit)}
        end
      end
    end

    action :set_cron, :string do
      description "Create or update a project cron by name: kind http (default; OpsCenter calls a path on the app), checkin (the app runs the job and reports each run) or command (runs a declared argv in one VM as the app's run user). Optional fields keep their current value on update."
      argument :project, :string, allow_nil?: false
      argument :name, :string, allow_nil?: false

      argument :schedule, :string,
        allow_nil?: false,
        description: "Cron expression, e.g. */10 * * * *."

      argument :path, :string, description: "kind http: path on the app, e.g. /api/cron/cleanup. Not for checkin."

      argument :kind, :string,
        constraints: [match: ~r/\A(http|checkin|command)\z/],
        description:
          "http (default): OpsCenter calls path on a replica. checkin: the app runs the job and reports it. command: a declared argv runs in the VM."

      argument :grace_s, :integer,
        description: "kind checkin: seconds after a slot a success may arrive before CronCheckinLate (default 900)."

      argument :command, {:array, :string},
        description:
          ~s(Kind command: the argv, e.g. ["php", "artisan", "schedule:run"]. A list, never a shell string; runs in /opt/app as the app's run user, output discarded.)

      argument :timezone, :string, description: "IANA zone, default Etc/UTC."
      argument :method, :string, constraints: [match: ~r/\A(get|post)\z/i]

      argument :secret_env, :string, description: "Env var name of the project's binding holding the trigger secret."

      argument :auth_header, :string, description: "Default authorization (sends Bearer <secret>)."

      argument :timeout_s, :integer
      argument :overlap, :string, constraints: [match: ~r/\A(skip|allow)\z/]
      argument :catch_up, :string, constraints: [match: ~r/\A(none|latest)\z/]
      argument :catch_up_window_s, :integer
      argument :retry, :boolean
      argument :paused, :boolean

      argument :public, :boolean,
        description: "true lets the public edge serve this path (default: refused from outside)."

      argument :alert_on_skip, :boolean,
        description: "false: skipped slots (scheduler down past one, or overlap) raise no alert (default true)."

      run fn input, ctx -> set_cron(input.arguments, ctx.actor) end
    end

    action :delete_cron, :string do
      description "Delete a project cron and its run history."
      argument :project, :string, allow_nil?: false
      argument :cron, :string, allow_nil?: false

      run fn input, ctx ->
        with {:ok, p} <- project(input.arguments.project),
             {:ok, c} <- cron(p, input.arguments.cron),
             :ok <- not_file_managed(c, "delete_cron") do
          audited(p, :cron_delete, "cron #{c.name}: delete", ctx.actor, fn ->
            Ash.destroy!(c, authorize?: false)
            sync_edge()
            {:ok, "#{p.slug}: cron #{c.name} deleted"}
          end)
        end
      end
    end

    action :run_cron_now, :string do
      description "Queue one run of a cron now (trigger manual), regardless of its schedule or pause."
      argument :project, :string, allow_nil?: false
      argument :cron, :string, allow_nil?: false

      run fn input, ctx ->
        with {:ok, p} <- project(input.arguments.project),
             {:ok, c} <- cron(p, input.arguments.cron),
             :ok <- runnable(c) do
          audited(p, :cron_run_now, "cron #{c.name}: run now", ctx.actor, fn ->
            {:ok, _} = Oban.insert(CronRunner.job(c.id, DateTime.utc_now(), :manual))

            {:ok, "#{p.slug}: cron #{c.name} queued; see cron_runs(project: \"#{p.slug}\", cron: \"#{c.name}\")"}
          end)
        end
      end
    end

    action :pause_cron, :string do
      description "Pause a cron: its slots are skipped silently until resumed (no catch-up of the pause)."
      argument :project, :string, allow_nil?: false
      argument :cron, :string, allow_nil?: false
      run fn input, ctx -> set_paused(input.arguments, true, ctx.actor) end
    end

    action :resume_cron, :string do
      description "Resume a paused cron from its next slot."
      argument :project, :string, allow_nil?: false
      argument :cron, :string, allow_nil?: false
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

  defp set_cron(args, actor) do
    with {:ok, p} <- project(args.project),
         existing = find(p, args.name),
         :ok <- not_file_managed(existing, "set_cron"),
         attrs = attrs(args, existing),
         :ok <- path_given(attrs),
         :ok <- edge_deniable(attrs) do
      audited(p, :cron_set, "cron #{args.name}: #{args.schedule} #{target(attrs)}", actor, fn ->
        case Cron.upsert(
               Map.merge(%{project_id: p.id, name: args.name, schedule: args.schedule}, attrs),
               authorize?: false
             ) do
          {:ok, c} ->
            sync_edge()
            {:ok, describe_set(p, c, existing)}

          {:error, e} ->
            # B-5396: one plain line, not Ash's dump with a stack trace.
            {:error, "set_cron refused: #{refusal(e)}"}
        end
      end)
    end
  end

  # B-43: a file-managed cron changes only through the app's repository file;
  # pause, resume and run-now stay operator overrides.
  defp not_file_managed(%Cron{source: :file, name: name}, action),
    do:
      {:error,
       "#{action} refused: cron #{name} is managed by the app's .opscenter/cron.yml. Change it there and deploy; " <>
         "pause_cron, resume_cron and run_cron_now still work."}

  defp not_file_managed(_cron, _action), do: :ok

  # B-21 review: a non-public cron must have an edge deny key, or the public
  # edge would serve it with nothing saying so. Fail closed. The domain only
  # matters for wildcards (skipped by design), so a probe host checks the path.
  # B-42: an http cron needs a path; check-in and command crons have none.
  defp path_given(%{kind: kind}) when kind in [:checkin, :command], do: :ok
  defp path_given(%{path: path}) when is_binary(path) and path != "", do: :ok

  defp path_given(_attrs),
    do: {:error, ~s{set_cron refused: an http cron needs a path (or set kind: "checkin" or "command")}}

  defp runnable(%{kind: :checkin, name: name}),
    do: {:error, "cron #{name} is a check-in cron: the app runs it and OpsCenter only watches its check-ins"}

  defp runnable(_c), do: :ok

  # Check-in (B-42) and command (B-44) crons have no path: nothing for the
  # edge to refuse.
  defp edge_deniable(%{kind: kind}) when kind in [:checkin, :command], do: :ok
  defp edge_deniable(%{public: true}), do: :ok

  defp edge_deniable(attrs) do
    path = Map.get(attrs, :path)

    if is_binary(path) and HAProxyConfigSync.cron_deny_key("probe.invalid", path),
      do: :ok,
      else:
        {:error,
         "set_cron refused: the public edge can't refuse path #{inspect(path)} (it decodes to characters " <>
           "an edge deny key may not hold). Use a plain path, or set public: true if it is meant to be public."}
  end

  defp attrs(args, existing) do
    # `false` is a value (public: false must be settable), so filter on nil
    # only: in a comprehension a bare `v = Map.get(...)` is a filter that also
    # drops false.
    given =
      for f <- @optional,
          {:ok, v} <- [Map.fetch(args, f)],
          not is_nil(v),
          into: %{},
          do: {f, cast(f, v)}

    kept = if existing, do: Map.take(existing, @optional), else: %{}
    merged = Map.merge(kept, given)

    # B-44: switching kind drops the other kind's target; a new command cron
    # gets the design's longer default timeout.
    case Map.get(merged, :kind, :http) do
      :command ->
        merged
        |> Map.put(:path, nil)
        |> Map.put_new(
          :timeout_s,
          if(existing && existing.kind == :command, do: existing.timeout_s, else: 300)
        )

      # B-42: a check-in cron has neither a path nor a command.
      :checkin ->
        merged |> Map.put(:path, nil) |> Map.put(:command, nil)

      _ ->
        Map.put(merged, :command, nil)
    end
  end

  # What a cron runs, for messages: "POST /path", "command php artisan …" or
  # "check-in, grace 900s,".
  defp target(%{kind: :checkin} = c), do: "check-in, grace #{Map.get(c, :grace_s) || 900}s,"

  defp target(%{kind: :command, command: argv}) when is_list(argv), do: "command " <> Enum.join(argv, " ")

  defp target(%{kind: :command}), do: "command"

  defp target(c) do
    method = c |> Map.get(:method, :post) |> to_string() |> String.upcase()
    "#{method} #{Map.get(c, :path)}"
  end

  defp cast(f, v) when f in [:kind, :method, :overlap, :catch_up] and is_binary(v),
    do: v |> String.downcase() |> String.to_existing_atom()

  defp cast(_f, v), do: v

  defp describe_set(p, %{kind: :checkin} = c, existing) do
    verb = if existing, do: "updated", else: "created"
    next = Schedule.next_at(c, DateTime.utc_now())

    "#{p.slug}: check-in cron #{c.name} #{verb} on \"#{c.schedule}\" (#{c.timezone}), grace #{c.grace_s}s; " <>
      "next slot #{fmt(next)}. The app runs the job and reports each run to " <>
      "POST /api/internal/crons/#{c.name}/checkin with its HEARTBEAT_TOKEN (runtime helpers: checkin / " <>
      "with_checkin); CronCheckinLate fires when no success arrives within the grace."
  end

  defp describe_set(p, c, existing) do
    verb = if existing, do: "updated", else: "created"
    next = Schedule.next_at(c, DateTime.utc_now())

    [
      "#{p.slug}: cron #{c.name} #{verb}: #{target(Map.from_struct(c))} on \"#{c.schedule}\" (#{c.timezone}); next run #{fmt(next)}.",
      edge_note(c),
      binding_warning(p, c),
      secret_warning(c)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp edge_note(%{kind: :command} = c),
    do: "Runs in one VM as the app's run user (timeout #{c.timeout_s}s, output discarded); no edge path."

  defp edge_note(%{public: true}), do: "public: true — the public edge serves this path."
  defp edge_note(_c), do: "The public edge refuses this path from outside (public: false)."

  # B-21 review: the edge does not normalise `..`, so its deny rule is defence
  # in depth; the trigger secret is the real control.
  defp secret_warning(%{kind: :command}), do: nil

  defp secret_warning(%{public: false, secret_env: nil}),
    do:
      "WARNING: no secret_env: the app can't tell OpsCenter's calls from anyone else's. " <>
        "The edge rule is defence in depth only; set a trigger secret (set_secret, then set_cron secret_env)."

  defp secret_warning(_c), do: nil

  defp binding_warning(_p, %{secret_env: nil}), do: nil

  defp binding_warning(p, %{secret_env: env}) do
    active? =
      p.slug
      |> ContainerBinding.list_for_project!(authorize?: false)
      |> Enum.any?(&(&1.env_var_name == env and &1.is_active))

    if !active?,
      do: "WARNING: #{p.slug} has no active binding #{env}; runs will fail until it exists (set_secret / set_binding)."
  end

  defp set_paused(args, paused, actor) do
    with {:ok, p} <- project(args.project),
         {:ok, c} <- cron(p, args.cron) do
      type = if paused, do: :cron_pause, else: :cron_resume

      audited(p, type, "cron #{c.name}: #{if paused, do: "pause", else: "resume"}", actor, fn ->
        c = Ash.update!(c, %{paused: paused}, action: :update, authorize?: false)

        {:ok,
         "#{p.slug}: cron #{c.name} #{if paused, do: "paused", else: "resumed; next run #{fmt(Schedule.next_at(c, DateTime.utc_now()))}"}"}
      end)
    end
  end

  # --- read ---------------------------------------------------------------------

  defp list(p) do
    now = DateTime.utc_now()

    case Cron.for_project!(p.id, authorize?: false) do
      [] ->
        "#{p.slug}: no crons. Add one with set_cron."

      crons ->
        lines =
          Enum.map(crons, fn c ->
            last =
              case CronRun.for_cron!(c.id, authorize?: false, query: [limit: 1]) do
                [r | _] -> "last #{r.status} at #{fmt(r.slot_at)}"
                [] -> "never run"
              end

            flags =
              [
                c.source == :file && "source: file (.opscenter/cron.yml)",
                c.paused && "PAUSED",
                c.public && "public",
                !c.alert_on_skip && "skips quiet",
                c.secret_env && "secret #{c.secret_env}"
              ]
              |> Enum.filter(& &1)
              |> Enum.join(", ")

            "- #{c.name}: #{target(Map.from_struct(c))} \"#{c.schedule} #{c.timezone}\"; " <>
              "next #{if c.paused, do: "(paused)", else: fmt(Schedule.next_at(c, now))}; #{last}" <>
              if(flags == "", do: "", else: " [#{flags}]")
          end)

        Enum.join(["#{p.slug}: #{length(crons)} cron(s)" | lines], "\n")
    end
  end

  defp runs(c, limit) do
    case CronRun.for_cron!(c.id, authorize?: false, query: [limit: limit]) do
      [] ->
        "cron #{c.name}: no runs yet"

      rows ->
        Enum.join(
          ["cron #{c.name}: last #{length(rows)} run(s)"] ++
            Enum.map(rows, fn r ->
              "- #{fmt(r.slot_at)} #{r.trigger} #{r.status}" <>
                if(r.http_status, do: " http=#{r.http_status}", else: "") <>
                if(r.exit_code, do: " exit=#{r.exit_code}", else: "") <>
                if(r.replica, do: " replica=#{r.replica}", else: "") <>
                if(r.duration_ms, do: " #{r.duration_ms}ms", else: "") <>
                if(r.attempts > 1, do: " attempts=#{r.attempts}", else: "") <>
                if(r.error, do: " — #{r.error}", else: "")
            end),
          "\n"
        )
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
    Cron
    |> Ash.Query.filter(project_id == ^p.id and name == ^name)
    |> Ash.read_one!(authorize?: false)
  end

  defp cron(p, name) do
    case find(p, name) do
      nil ->
        known = p.id |> Cron.for_project!(authorize?: false) |> Enum.map_join(", ", & &1.name)

        {:error, "#{p.slug} has no cron #{inspect(name)} (known: #{if known == "", do: "none", else: known})"}

      c ->
        {:ok, c}
    end
  end

  # What the errors say, without Ash's bread crumbs, class name and stack.
  defp refusal(%{errors: [_ | _] = errors}) do
    errors
    |> Enum.map(fn e -> Map.get(e, :message) || "invalid #{Map.get(e, :field) || "input"}" end)
    |> Enum.uniq()
    |> Enum.join("; ")
  end

  defp refusal(_other), do: "invalid input"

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

  # B-21: a non-public cron path is refused by the public edge; push the deny
  # map now rather than at the next deriver tick.
  defp sync_edge do
    if Application.get_env(:ops_center, :cron_edge_sync_on_change, true),
      do: Task.start(fn -> HAProxyConfigSync.sync_domain_maps() end)

    :ok
  end

  defp fmt(nil), do: "-"
  defp fmt(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end

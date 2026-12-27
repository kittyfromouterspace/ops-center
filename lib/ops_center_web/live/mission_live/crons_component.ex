defmodule OpsCenterWeb.MissionLive.CronsComponent do
  @moduledoc """
  B-21: the CRONS tab of the project page.

  Everyone who can open the project sees its crons and their run history.
  Admins also create, edit, delete, pause, resume and run them. Every write
  goes through `OpsCenter.Domain.CronControl` with the signed-in user as the
  actor, so the UI is held to the same admin policy and leaves the same
  `OperatorAction` rows as the MCP tools. The component never writes the Ash
  resources itself.

  Run history shows status, HTTP status, replica, duration and the bounded
  error class. Response bodies are not stored anywhere (GDPR), so there is
  nothing more to show.
  """

  use OpsCenterWeb, :live_component

  alias OpsCenter.Crons.Schedule
  alias OpsCenter.Domain.Cron
  alias OpsCenter.Domain.CronControl
  alias OpsCenter.Domain.CronRun

  @history_limit 20

  # Form field => how its string value becomes a set_cron argument.
  @strings ~w(kind timezone method secret_env auth_header overlap catch_up)
  @integers ~w(timeout_s catch_up_window_s grace_s)
  @booleans ~w(retry paused public alert_on_skip)

  @impl true
  def mount(socket) do
    {:ok, assign(socket, editing: nil, history: %{}, notice: nil, form_error: nil, message: nil)}
  end

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    {:ok, assign(socket, :rows, load_rows(socket.assigns.project))}
  end

  # --- events ---------------------------------------------------------------------

  @impl true
  def handle_event("cron_new", _params, socket),
    do: {:noreply, assign(socket, editing: :new, form_error: nil, notice: nil, message: nil)}

  def handle_event("cron_edit", %{"name" => name}, socket),
    do: {:noreply, assign(socket, editing: name, form_error: nil, notice: nil, message: nil)}

  def handle_event("cron_cancel", _params, socket), do: {:noreply, assign(socket, editing: nil, form_error: nil)}

  def handle_event("cron_save", %{"cron" => params}, socket) do
    args =
      Map.put(set_args(params, socket.assigns.editing), :project, socket.assigns.project.slug)

    case run(socket, :set_cron, args) do
      {:ok, msg} ->
        {:noreply,
         socket
         |> assign(
           editing: nil,
           form_error: nil,
           notice: warnings(msg),
           message: {:info, summary(msg)}
         )
         |> reload()}

      {:error, :forbidden} ->
        {:noreply, assign(socket, message: {:error, forbidden()})}

      {:error, msg} ->
        {:noreply, assign(socket, form_error: "Not saved: " <> msg, message: nil)}
    end
  end

  def handle_event("cron_history", %{"name" => name}, socket) do
    history =
      if Map.has_key?(socket.assigns.history, name),
        do: Map.delete(socket.assigns.history, name),
        else: Map.put(socket.assigns.history, name, history_rows(socket.assigns.rows, name))

    {:noreply, assign(socket, :history, history)}
  end

  def handle_event(event, %{"name" => name}, socket)
      when event in ["cron_pause", "cron_resume", "cron_run_now", "cron_delete"] do
    action =
      %{
        "cron_pause" => :pause_cron,
        "cron_resume" => :resume_cron,
        "cron_run_now" => :run_cron_now,
        "cron_delete" => :delete_cron
      }[event]

    socket =
      case run(socket, action, %{project: socket.assigns.project.slug, cron: name}) do
        {:ok, msg} -> assign(socket, message: {:info, msg}, notice: nil)
        {:error, :forbidden} -> assign(socket, message: {:error, forbidden()})
        {:error, msg} -> assign(socket, message: {:error, msg})
      end

    {:noreply, socket |> update(:history, &Map.delete(&1, name)) |> reload()}
  end

  # B-5396: CronControl's refusals start with the MCP tool's name
  # ("set_cron refused: ..."), which means nothing on the page.
  defp without_tool_name(message), do: String.replace(message, ~r/\A[a-z_]+ refused: /, "")

  # CronControl returns its refusals as text; Ash wraps that text in an
  # error class. B-5396: show the text, not the class's printed form.
  defp refusal_text(%Ash.Error.Unknown{errors: [%{error: text} | _]}) when is_binary(text),
    do: text |> String.split("\n", parts: 2) |> List.first()

  defp refusal_text(error), do: OpsCenterWeb.ErrorMessage.message(error)

  defp run(socket, action, args) do
    CronControl
    |> Ash.ActionInput.for_action(action, args,
      actor: socket.assigns.current_user,
      authorize?: true
    )
    |> Ash.run_action()
    |> case do
      {:ok, msg} -> {:ok, msg}
      {:error, %Ash.Error.Forbidden{}} -> {:error, :forbidden}
      {:error, err} -> {:error, err |> refusal_text() |> without_tool_name()}
    end
  end

  defp forbidden, do: "Only admins can change crons."

  defp summary(msg), do: msg |> String.split("WARNING:", parts: 2) |> hd() |> String.trim()

  # set_cron appends its warnings ("WARNING: …") after the summary.
  defp warnings(msg) do
    case String.split(msg, "WARNING:", parts: 2) do
      [_summary, rest] -> "WARNING:" <> rest
      _ -> nil
    end
  end

  @doc false
  # Form params → set_cron arguments. Blank optional fields are left out, so
  # set_cron keeps the cron's current value (or its default on create). On
  # edit the name comes from the row being edited, not from the form.
  def set_args(params, editing) do
    name = if is_binary(editing), do: editing, else: String.trim(params["name"] || "")

    base = %{
      name: name,
      schedule: String.trim(params["schedule"] || ""),
      path: String.trim(params["path"] || "")
    }

    # `false` is a value: generate the cast result instead of matching it in a
    # filter, which would drop false.
    optional =
      for {key, value} <- params,
          key in (@strings ++ @integers ++ @booleans),
          v <- [cast(key, value)],
          v != nil,
          into: %{},
          do: {String.to_existing_atom(key), v}

    optional
    |> Map.merge(base)
    |> put_command(params)
  end

  # B-44: the argv is one argument per line (never a shell string). Only a
  # command cron sends it; blank lines and surrounding spaces are dropped.
  defp put_command(args, %{"kind" => "command", "command" => text}) when is_binary(text) do
    case text
         |> String.split(["\r\n", "\n"])
         |> Enum.map(&String.trim/1)
         |> Enum.reject(&(&1 == "")) do
      [] -> args
      argv -> Map.put(args, :command, argv)
    end
  end

  defp put_command(args, _params), do: args

  defp argv_text(argv) when is_list(argv), do: Enum.join(argv, "\n")

  defp argv_text(_), do: ""

  defp cast(key, value) when key in @strings do
    case String.trim(value || "") do
      "" -> nil
      v -> v
    end
  end

  defp cast(key, value) when key in @integers do
    case Integer.parse(String.trim(value || "")) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp cast(key, value) when key in @booleans, do: value == "true"

  defp reload(socket), do: assign(socket, :rows, load_rows(socket.assigns.project))

  # --- data ----------------------------------------------------------------------

  defp load_rows(project) do
    now = DateTime.utc_now()

    # authz: project access checked in MissionLive.mount; this project's crons only
    project.id
    |> Cron.for_project!(authorize?: false)
    |> Enum.map(fn c ->
      # authz: as above; runs of this project's own crons
      last = c.id |> CronRun.for_cron!(authorize?: false, query: [limit: 1]) |> List.first()
      %{cron: c, next: if(c.paused, do: nil, else: Schedule.next_at(c, now)), last: last}
    end)
  rescue
    _ -> []
  end

  defp history_rows(rows, name) do
    case Enum.find(rows, &(&1.cron.name == name)) do
      # authz: project access checked in MissionLive.mount; runs of a cron of this project
      %{cron: c} -> CronRun.for_cron!(c.id, authorize?: false, query: [limit: @history_limit])
      nil -> []
    end
  end

  defp form_values(:new, _rows), do: Cron |> struct() |> Map.from_struct() |> Map.put(:name, "")

  defp form_values(name, rows) do
    case Enum.find(rows, &(&1.cron.name == name)) do
      %{cron: c} -> Map.from_struct(c)
      nil -> form_values(:new, rows)
    end
  end

  # --- view ----------------------------------------------------------------------

  defp status_class(:succeeded), do: "badge-success"
  defp status_class(s) when s in [:failed, :timeout, :no_replica], do: "badge-error"
  defp status_class(:running), do: "badge-info"
  defp status_class(_), do: "badge-warning"

  defp duration(nil), do: "—"
  defp duration(ms) when ms < 10_000, do: "#{ms} ms"
  defp duration(ms), do: "#{Float.round(ms / 1000, 1)} s"

  defp message_class({:info, _}), do: "alert-info"
  defp message_class({:error, _}), do: "alert-error"

  defp up(atom), do: atom |> to_string() |> String.upcase()

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns, :values, assigns.editing && form_values(assigns.editing, assigns.rows))

    ~H"""
    <div id="mission-crons" phx-target={@myself}>
      <div class="flex items-center justify-between mb-4 gap-4">
        <p class="text-sm text-base-content/60 tracking-wider">
          Crons the control plane runs against a healthy replica of this mission (HTTP). Runs are kept 30 days.
        </p>
        <button
          :if={@admin? and @editing == nil}
          class="btn btn-sm btn-primary"
          phx-click="cron_new"
          phx-target={@myself}
        >
          New cron
        </button>
      </div>

      <div :if={@message} id="cron-message" class={"alert text-sm mb-4 " <> message_class(@message)}>
        {elem(@message, 1)}
      </div>
      <div :if={@notice} class="alert alert-warning text-sm mb-4">{@notice}</div>

      <.cron_form
        :if={@admin? and @editing}
        values={@values}
        editing={@editing}
        error={@form_error}
        myself={@myself}
      />

      <div :if={@rows == []} class="cyber-card p-4 text-sm text-base-content/60">
        No crons yet. <span :if={@admin?}>Add one with <em>New cron</em>, or</span>
        <span :if={!@admin?}>An admin can add one here or</span>
        over MCP with <span class="font-mono">set_cron</span>.
      </div>

      <div :if={@rows != []} class="cyber-card overflow-x-auto">
        <table class="table table-sm">
          <thead>
            <tr>
              <th class="uppercase text-xs tracking-wider">Name</th>
              <th class="uppercase text-xs tracking-wider">Request</th>
              <th class="uppercase text-xs tracking-wider">Schedule</th>
              <th class="uppercase text-xs tracking-wider">Next</th>
              <th class="uppercase text-xs tracking-wider">Last</th>
              <th class="uppercase text-xs tracking-wider">Flags</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <%= for row <- @rows do %>
              <tr>
                <td class="font-mono text-xs">{row.cron.name}</td>
                <td class="font-mono text-xs">
                  <span :if={row.cron.kind == :checkin}>check-in (grace {row.cron.grace_s}s)</span>
                  <span :if={row.cron.kind == :command}>$ {Enum.join(row.cron.command || [], " ")}</span>
                  <span :if={row.cron.kind == :http}>{up(row.cron.method)} {row.cron.path}</span>
                </td>
                <td class="font-mono text-xs">{row.cron.schedule} {row.cron.timezone}</td>
                <td class="text-xs">
                  <span :if={row.cron.paused}>PAUSED</span><.time
                    :if={!row.cron.paused}
                    at={row.next}
                  />
                </td>
                <td class="text-xs">
                  <span :if={row.last} class={"badge badge-sm " <> status_class(row.last.status)}>
                    {row.last.status}
                  </span>
                  <span :if={row.last} class="text-base-content/50"><.time at={row.last.slot_at} /></span>
                  <span :if={!row.last} class="text-base-content/40">never run</span>
                </td>
                <td class="text-xs space-x-1">
                  <span
                    :if={row.cron.source == :file}
                    class="badge badge-sm badge-info"
                    title="Declared in the app's .opscenter/cron.yml: change it there"
                  >
                    file
                  </span>
                  <span :if={row.cron.public} class="badge badge-sm">public</span>
                  <span :if={!row.cron.alert_on_skip} class="badge badge-sm badge-ghost">skips quiet</span>
                  <span :if={row.cron.retry} class="badge badge-sm badge-ghost">retry</span>
                  <span :if={row.cron.secret_env} class="badge badge-sm badge-ghost font-mono">
                    {row.cron.secret_env}
                  </span>
                </td>
                <td class="whitespace-nowrap text-right">
                  <button
                    class="btn btn-xs btn-ghost"
                    phx-click="cron_history"
                    phx-value-name={row.cron.name}
                    phx-target={@myself}
                  >
                    History
                  </button>
                  <span :if={@admin?}>
                    <button
                      :if={row.cron.kind != :checkin}
                      class="btn btn-xs"
                      phx-click="cron_run_now"
                      phx-value-name={row.cron.name}
                      phx-target={@myself}
                      data-confirm={"Run #{row.cron.name} now?"}
                    >
                      Run now
                    </button>
                    <button
                      :if={!row.cron.paused}
                      class="btn btn-xs"
                      phx-click="cron_pause"
                      phx-value-name={row.cron.name}
                      phx-target={@myself}
                    >
                      Pause
                    </button>
                    <button
                      :if={row.cron.paused}
                      class="btn btn-xs"
                      phx-click="cron_resume"
                      phx-value-name={row.cron.name}
                      phx-target={@myself}
                    >
                      Resume
                    </button>
                    <button
                      :if={row.cron.source != :file}
                      class="btn btn-xs"
                      phx-click="cron_edit"
                      phx-value-name={row.cron.name}
                      phx-target={@myself}
                    >
                      Edit
                    </button>
                    <button
                      :if={row.cron.source != :file}
                      class="btn btn-xs btn-error btn-outline"
                      phx-click="cron_delete"
                      phx-value-name={row.cron.name}
                      phx-target={@myself}
                      data-confirm={"Delete #{row.cron.name} and its run history?"}
                    >
                      Delete
                    </button>
                  </span>
                </td>
              </tr>
              <tr :if={Map.has_key?(@history, row.cron.name)}>
                <td colspan="7" class="bg-base-200/40">
                  <.history id={"cron-history-#{row.cron.name}"} runs={@history[row.cron.name]} />
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :runs, :list, required: true

  defp history(assigns) do
    ~H"""
    <div id={@id}>
      <p :if={@runs == []} class="text-xs text-base-content/50 p-2">No runs yet.</p>
      <table :if={@runs != []} class="table table-xs">
        <thead>
          <tr>
            <th>Slot</th>
            <th>Trigger</th>
            <th>Started</th>
            <th>Duration</th>
            <th>Status</th>
            <th>HTTP</th>
            <th>Replica</th>
            <th>Attempts</th>
            <th>Error</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={r <- @runs}>
            <td class="font-mono"><.time at={r.slot_at} /></td>
            <td>{r.trigger}</td>
            <td class="font-mono"><.time at={r.started_at} /></td>
            <td>{duration(r.duration_ms)}</td>
            <td><span class={"badge badge-xs " <> status_class(r.status)}>{r.status}</span></td>
            <td>{r.http_status || "—"}</td>
            <td class="font-mono">{r.replica || "—"}</td>
            <td>{r.attempts}</td>
            <td class="text-base-content/70">{r.error || ""}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :values, :map, required: true
  attr :editing, :any, required: true
  attr :error, :string, default: nil
  attr :myself, :any, required: true

  defp cron_form(assigns) do
    ~H"""
    <form
      id="cron-form"
      class="cyber-card p-4 mb-4 space-y-3"
      phx-submit="cron_save"
      phx-target={@myself}
    >
      <h3 class="text-sm uppercase tracking-wider">
        {if @editing == :new, do: "New cron", else: "Edit #{@editing}"}
      </h3>
      <p :if={@error} id="cron-form-error" class="text-sm text-error">{@error}</p>

      <div class="grid grid-cols-1 md:grid-cols-3 gap-3 text-xs">
        <label class="form-control">
          <span>Name</span>
          <input
            type="text"
            name="cron[name]"
            value={@values.name}
            readonly={@editing != :new}
            class="input input-sm input-bordered font-mono"
            placeholder="cleanup-pending"
          />
        </label>
        <label class="form-control">
          <span>Schedule (cron expression)</span>
          <input
            type="text"
            name="cron[schedule]"
            value={@values.schedule}
            class="input input-sm input-bordered font-mono"
            placeholder="*/10 * * * *"
          />
        </label>
        <label class="form-control">
          <span>Time zone (IANA)</span>
          <input
            type="text"
            name="cron[timezone]"
            value={@values.timezone}
            class="input input-sm input-bordered font-mono"
          />
        </label>
        <label class="form-control">
          <span>Kind</span>
          <select name="cron[kind]" class="select select-sm select-bordered">
            <option
              :for={
                {k, label} <- [
                  {"http", "HTTP (OpsCenter calls a path)"},
                  {"checkin", "Check-in (the app runs it and reports)"},
                  {"command", "Command in the VM"}
                ]
              }
              value={k}
              selected={to_string(@values.kind) == k}
            >
              {label}
            </option>
          </select>
        </label>
        <label class="form-control">
          <span>Check-in grace (s, check-in only)</span>
          <input
            type="number"
            name="cron[grace_s]"
            value={@values.grace_s}
            min="60"
            max="86400"
            class="input input-sm input-bordered"
          />
        </label>
        <label class="form-control md:col-span-3">
          <span>Command (command only): one argument per line, never a shell string; runs in /opt/app as the app's run user</span>
          <textarea
            name="cron[command]"
            rows="3"
            class="textarea textarea-sm textarea-bordered font-mono"
            placeholder={"php\nartisan\nschedule:run"}
          >{argv_text(@values.command)}</textarea>
        </label>
        <label class="form-control">
          <span>Method (HTTP only)</span>
          <select name="cron[method]" class="select select-sm select-bordered">
            <option :for={m <- ["post", "get"]} value={m} selected={to_string(@values.method) == m}>
              {String.upcase(m)}
            </option>
          </select>
        </label>
        <label class="form-control md:col-span-2">
          <span>Path on the app (HTTP only)</span>
          <input
            type="text"
            name="cron[path]"
            value={@values.path}
            class="input input-sm input-bordered font-mono"
            placeholder="/api/cron/cleanup"
          />
        </label>
        <label class="form-control">
          <span>Secret binding (env var name, never a value)</span>
          <input
            type="text"
            name="cron[secret_env]"
            value={@values.secret_env}
            class="input input-sm input-bordered font-mono"
            placeholder="CRON_SECRET"
          />
        </label>
        <label class="form-control">
          <span>Auth header</span>
          <input
            type="text"
            name="cron[auth_header]"
            value={@values.auth_header}
            class="input input-sm input-bordered font-mono"
          />
        </label>
        <label class="form-control">
          <span>Timeout (s)</span>
          <input
            type="number"
            name="cron[timeout_s]"
            value={@values.timeout_s}
            min="1"
            max="3600"
            class="input input-sm input-bordered"
          />
        </label>
        <label class="form-control">
          <span>Overlap</span>
          <select name="cron[overlap]" class="select select-sm select-bordered">
            <option :for={o <- ["skip", "allow"]} value={o} selected={to_string(@values.overlap) == o}>
              {o}
            </option>
          </select>
        </label>
        <label class="form-control">
          <span>Catch-up after an outage</span>
          <select name="cron[catch_up]" class="select select-sm select-bordered">
            <option
              :for={o <- ["none", "latest"]}
              value={o}
              selected={to_string(@values.catch_up) == o}
            >
              {o}
            </option>
          </select>
        </label>
        <label class="form-control">
          <span>Catch-up window (s)</span>
          <input
            type="number"
            name="cron[catch_up_window_s]"
            value={@values.catch_up_window_s}
            min="60"
            max="604800"
            class="input input-sm input-bordered"
          />
        </label>
      </div>

      <div class="flex flex-wrap gap-4 text-xs">
        <.check name="retry" label="Retry failed runs (idempotent jobs only)" checked={@values.retry} />
        <.check name="paused" label="Paused" checked={@values.paused} />
        <.check name="public" label="Public (the edge serves this path)" checked={@values.public} />
        <.check name="alert_on_skip" label="Alert on skipped slots" checked={@values.alert_on_skip} />
      </div>

      <div class="flex gap-2">
        <button type="submit" class="btn btn-sm btn-primary">Save</button>
        <button
          type="button"
          class="btn btn-sm btn-ghost"
          phx-click="cron_cancel"
          phx-target={@myself}
        >Cancel</button>
      </div>
    </form>
    """
  end

  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :checked, :boolean, default: false

  defp check(assigns) do
    ~H"""
    <label class="flex items-center gap-2">
      <input type="hidden" name={"cron[#{@name}]"} value="false" />
      <input
        type="checkbox"
        name={"cron[#{@name}]"}
        value="true"
        checked={@checked}
        class="checkbox checkbox-xs"
      />
      {@label}
    </label>
    """
  end
end

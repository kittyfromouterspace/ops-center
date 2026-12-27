defmodule OpsCenterWeb.MissionsLive do
  @moduledoc """
  Every mission, grouped by product family (B-310, moved here from Mission
  Control in B-2495 b). A family is one collapsible row carrying its worst
  member's state; ungrouped missions sit beside it, worst first. The state pill
  is replica truth (`MissionControl.mission_groups/2`), not `projects.status`,
  which B-673 found stale.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [filter_projects: 2]

  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.Server
  alias OpsCenter.MissionControl
  alias OpsCenterWeb.FirstRun

  # B-5395: the stacks `FleetControl :add_project` accepts, as words.
  @stacks [
    {"Phoenix", "phoenix"},
    {"Elixir/OTP (no web framework)", "otp"},
    {"Laravel", "laravel"},
    {"PHP (plain)", "php_plain"},
    {"Next.js", "nextjs"},
    {"Flask", "flask"},
    {"Static site", "static"}
  ]

  @new_mission %{"branch" => "main", "stack" => "phoenix"}

  @impl true
  def mount(_params, _session, socket) do
    socket =
      assign(socket,
        page_title: "Missions",
        expanded_groups: MapSet.new(),
        # B-5398: one predicate decides who may run an action.
        admin?: can?(socket.assigns.current_user, :admin),
        show_form: false,
        mission_form: to_form(@new_mission, as: :mission),
        mission_error: nil,
        servers: []
      )

    {:ok, load(socket)}
  end

  # B-5395: the form is part of the address (`/missions?new=1`), so the
  # first-run checklist and the header can link to it.
  @impl true
  def handle_params(params, _uri, socket) do
    show? = socket.assigns.admin? and params["new"] == "1"

    socket =
      if show? and not socket.assigns.show_form,
        do: assign(socket, servers: server_names(), mission_error: nil),
        else: socket

    {:noreply, assign(socket, show_form: show?)}
  end

  # A guarded event (OpsCenterWeb.StepUp): the repository named here decides
  # which code runs on the servers.
  @impl true
  def handle_event("create_mission", %{"mission" => params}, socket) do
    if socket.assigns.admin? do
      create_mission(socket, params)
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_group", %{"family" => family}, socket) do
    expanded = socket.assigns.expanded_groups

    expanded =
      if MapSet.member?(expanded, family),
        do: MapSet.delete(expanded, family),
        else: MapSet.put(expanded, family)

    {:noreply, assign(socket, :expanded_groups, expanded)}
  end

  defp create_mission(socket, params) do
    params = Map.take(params, ~w(name slug repo stack branch domain target_servers))
    servers = params |> Map.get("target_servers", []) |> List.wrap() |> Enum.reject(&(&1 == ""))

    args =
      params
      |> Map.put("target_servers", servers)
      |> Map.new(fn {k, v} -> {k, if(is_binary(v), do: String.trim(v), else: v)} end)
      |> Map.reject(fn {k, v} -> k in ~w(domain branch) and v == "" end)

    with :ok <- check_filled(args),
         {:ok, _message} <- add_project(args, socket.assigns.current_user) do
      {:noreply,
       socket
       |> put_flash(
         :info,
         "Mission #{args["name"]} added. Next: prepare its servers with Provision on the Settings tab."
       )
       |> push_navigate(to: ~p"/missions/#{args["slug"]}")}
    else
      {:error, message} ->
        {:noreply, assign(socket, mission_error: message, mission_form: to_form(params, as: :mission))}
    end
  end

  defp check_filled(args) do
    cond do
      Enum.any?(~w(name slug repo stack), &(Map.get(args, &1, "") == "")) ->
        {:error, "Fill in the name, the slug, the repository and the stack."}

      args["target_servers"] == [] ->
        {:error, "Choose at least one server for the mission to run on."}

      true ->
        :ok
    end
  end

  defp add_project(args, user) do
    FleetControl
    |> Ash.ActionInput.for_action(:add_project, args, actor: user)
    |> Ash.run_action()
    |> case do
      {:ok, message} -> {:ok, message}
      {:error, error} -> {:error, add_error_message(error)}
    end
  end

  defp add_error_message(error) do
    case Ash.Error.to_error_class(error) do
      %Ash.Error.Forbidden{} ->
        "Only an admin can add a mission."

      %{errors: [%{error: message} | _]} when is_binary(message) ->
        "The mission could not be added: #{plain(message)}"

      _ ->
        "The mission could not be added. Check the fields and try again."
    end
  end

  # The action's messages are written for the API, which says "project".
  defp plain(message) do
    message
    |> String.replace(~r/^could not add project "[^"]*": /, "")
    |> String.replace("project", "mission")
  end

  # authz: names only, for an admin (the form is not shown to anyone else).
  defp server_names do
    case Ash.read(Server, authorize?: false) do
      {:ok, servers} -> servers |> Enum.map(& &1.name) |> Enum.sort()
      _ -> []
    end
  end

  defp stacks, do: @stacks

  defp load(socket) do
    groups =
      MissionControl.mission_groups(socket.assigns.current_user, fn projects ->
        projects |> Enum.reject(& &1.system) |> filter_projects(socket) |> one_row_per_pair()
      end)

    count =
      Enum.reduce(groups, 0, fn
        %{kind: :group, count: n}, acc -> acc + n
        _, acc -> acc + 1
      end)

    socket
    |> assign(mission_groups: groups, mission_count: count, platform: platform(socket))
    |> assign_first_run(groups)
  end

  # B-5395: with no missions, an admin sees what the installation still
  # needs. Nobody else can do those steps, so they are not shown them.
  defp assign_first_run(socket, []) do
    if socket.assigns.admin? do
      steps = FirstRun.steps(socket.assigns.current_user)
      assign(socket, first_run_steps: if(FirstRun.first_run?(steps), do: steps))
    else
      assign(socket, first_run_steps: nil)
    end
  end

  defp assign_first_run(socket, _groups), do: assign(socket, first_run_steps: nil)

  # B-5260: a linked test/live pair is one row, the live one (its page has the
  # TEST | LIVE switch). A test project whose live side the viewer can't see
  # keeps its own row.
  defp one_row_per_pair(projects) do
    covered =
      for %{environment: :live, environment_of: of} <- projects,
          is_binary(of),
          into: MapSet.new(),
          do: of

    Enum.reject(projects, &(&1.environment == :test and MapSet.member?(covered, &1.slug)))
  end

  # B-5043: the platform's own projects, listed apart from the tenants' and
  # ungrouped. The read policy returns none to a non-admin.
  defp platform(socket) do
    user = socket.assigns.current_user

    if user.platform_role == :admin do
      user
      |> MissionControl.mission_groups(fn projects ->
        for p <- projects, p.system, do: %{p | mission_group: nil}
      end)
      |> Enum.map(& &1.summary)
    else
      []
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="max-w-5xl mx-auto">
      <.page_header title="Missions" subtitle={missions_subtitle(@mission_count)}>
        <:actions>
          <.button
            :if={@admin? and not @show_form}
            id="add-mission"
            patch={~p"/missions?new=1"}
            variant="primary"
            size="sm"
          >
            Add a mission
          </.button>
        </:actions>
      </.page_header>

      <section :if={@show_form} id="mission-new" class="cyber-card p-5 mb-8">
        <h2 class="text-base font-bold tracking-wider text-primary">Add a mission</h2>
        <p class="text-sm text-base-content/70 mt-1 mb-4">
          This records the mission. Its page then lets you provision it and follow the first build.
          Which stack fits is in the <a
            href={FirstRun.doc_url(:missions)}
            target="_blank"
            rel="noopener"
            class="link link-primary"
          >stack guide</a>.
        </p>

        <p
          :if={@mission_error}
          id="mission-form-error"
          role="alert"
          class="alert alert-error text-sm mb-4"
        >
          {@mission_error}
        </p>

        <p :if={@servers == []} id="mission-form-no-servers" class="alert alert-warning text-sm mb-4">
          <span>
            A mission runs on a server, and there are none yet. Add one with the <a
              href={FirstRun.doc_url(:servers)}
              target="_blank"
              rel="noopener"
              class="link"
            >host setup guide</a>, then come back.
          </span>
        </p>

        <.form
          for={@mission_form}
          id="mission-form"
          phx-submit="create_mission"
          class="grid grid-cols-1 md:grid-cols-2 gap-x-4 gap-y-1"
        >
          <.input field={@mission_form[:name]} label="Name" placeholder="Shop" required />
          <.input
            field={@mission_form[:slug]}
            label="Slug (lowercase letters, digits, - or _; also the database name)"
            placeholder="shop"
            pattern="[a-z0-9_-]+"
            maxlength="63"
            required
          />
          <.input
            field={@mission_form[:repo]}
            label="Repository (the Git address the build clones)"
            placeholder="git@github.com:example-org/shop.git"
            required
          />
          <.input field={@mission_form[:stack]} type="select" label="Stack" options={stacks()} />
          <.input field={@mission_form[:branch]} label="Branch or tag to follow" />
          <.input
            field={@mission_form[:domain]}
            label="Public domain (optional)"
            placeholder="shop.example.org"
          />

          <fieldset :if={@servers != []} id="mission-form-servers" class="md:col-span-2 mb-2">
            <legend class="text-sm mb-1">Servers to run on</legend>
            <div class="flex flex-wrap gap-x-6 gap-y-1">
              <label :for={name <- @servers} class="flex items-center gap-2 text-sm cursor-pointer">
                <input
                  type="checkbox"
                  name="mission[target_servers][]"
                  value={name}
                  checked={name in List.wrap(@mission_form[:target_servers].value)}
                  class="checkbox checkbox-sm checkbox-primary"
                />
                <span class="font-mono">{name}</span>
              </label>
            </div>
          </fieldset>

          <div class="md:col-span-2 flex gap-2">
            <.button
              type="submit"
              variant="primary"
              size="sm"
              disabled_reason={if @servers == [], do: "Add a server first."}
            >
              Add mission
            </.button>
            <.button id="mission-form-cancel" patch={~p"/missions"} variant="ghost" size="sm">
              Cancel
            </.button>
          </div>
        </.form>
      </section>

      <div :if={@mission_groups != []} class="flex flex-col gap-2" id="mission-groups">
        <%= for row <- @mission_groups do %>
          <%= if row.kind == :group do %>
            <% expanded = MapSet.member?(@expanded_groups, row.family) %>
            <button
              type="button"
              phx-click="toggle_group"
              phx-value-family={row.family}
              class="cyber-card p-3 flex items-center justify-between hover:border-primary/40 transition-colors text-left"
            >
              <span class="flex items-center gap-2 min-w-0">
                <span class="text-base-content/50 font-mono w-3">
                  {if expanded, do: "▾", else: "▸"}
                </span>
                <span class="text-sm font-bold text-primary tracking-wider truncate">{row.name}</span>
                <span class="text-xs text-base-content/40 font-mono">({row.count})</span>
              </span>
              <span class={"badge badge-sm " <> pill_class(row.pill)}>{pill_label(row.pill)}</span>
            </button>

            <div :if={expanded} class="pl-6 flex flex-col gap-2">
              <.mission_card :for={s <- row.members} s={s} />
            </div>
          <% else %>
            <.mission_card s={row.summary} />
          <% end %>
        <% end %>
      </div>
      <FirstRun.checklist :if={@first_run_steps} steps={@first_run_steps} />

      <div :if={@mission_groups == [] and is_nil(@first_run_steps)} id="missions-empty">
        <.empty_state
          message="No missions yet."
          icon_name="hero-folder"
        >
          <:action>
            <.link :if={@admin?} patch={~p"/missions?new=1"} class="link link-primary">
              Add a mission
            </.link>
            <span :if={!@admin?}>
              An admin adds missions and gives you access to them.
            </span>
          </:action>
        </.empty_state>
      </div>

      <section :if={@platform != []} id="platform-projects" class="mt-10">
        <div class="flex items-center gap-2 mb-2">
          <span class="text-primary/40 text-xs font-bold">//</span>
          <h2 class="text-lg font-bold tracking-wider text-primary uppercase">Platform</h2>
          <span class="flex-1 h-px bg-primary/10"></span>
        </div>
        <p class="text-xs text-base-content/50 mb-4">
          OpsCenter's own parts. Only admins see them, and they cannot be deleted.
        </p>
        <div class="flex flex-col gap-2">
          <.mission_card :for={s <- @platform} s={s} />
        </div>
      </section>
    </div>
    """
  end

  defp missions_subtitle(0), do: "The applications this OpsCenter runs."
  defp missions_subtitle(1), do: "The applications this OpsCenter runs: 1 mission."
  defp missions_subtitle(n), do: "The applications this OpsCenter runs: #{n} missions."

  attr :s, :map, required: true

  defp mission_card(assigns) do
    ~H"""
    <.link
      navigate={"/missions/#{@s.project.slug}"}
      class="cyber-card p-3 flex items-center justify-between hover:border-primary/40 transition-colors"
    >
      <span class="min-w-0">
        <span class="text-sm font-bold text-primary tracking-wider truncate">{@s.project.name}</span>
        <span class="badge badge-xs badge-outline font-mono tracking-wider ml-1">{env_badge(
          @s.project
        )}</span>
        <span class="text-xs text-base-content/50 font-mono ml-2">
          {@s.replica_count} replica{if @s.replica_count != 1, do: "s"}
          <span :if={@s.intent && @s.intent.desired_version}>
            · {short_hash(@s.intent.desired_version)}
          </span>
          <span :if={@s.project.repo}>· {@s.project.repo}</span>
        </span>
      </span>
      <span class="flex items-center gap-2 shrink-0">
        <span :if={@s[:pending]} class="text-xs text-base-content/60 hidden md:inline">
          {@s.pending.label}
        </span>
        <%!-- one line: tests and readers match the bare >OK< --%>
        <span
          class={"badge badge-sm " <> pill_class(@s.pill)}
          title={@s[:pending] && @s.pending.label}
        >{pill_label(@s.pill)}</span>
      </span>
    </.link>
    """
  end

  defp env_badge(%{environment: :live, environment_of: of}) when is_binary(of), do: "LIVE + TEST"
  # B-26: an unmarked project is a test site (OPS_CENTER_STAGE, noindex); say so.
  defp env_badge(project), do: OpsCenter.Projects.Stage.label(project)

  defp pill_class(:ok), do: "badge-success"
  defp pill_class(p) when p in [:drift, :down], do: "badge-error"
  defp pill_class(:warn), do: "badge-warning"
  defp pill_class(:paused), do: "badge-warning badge-outline"
  # B-5112: an update on its way (release step, newer GitHub head, a hold).
  defp pill_class(:updating), do: "badge-info"
  defp pill_class(_), do: "badge-ghost"

  defp pill_label(:no_intent), do: "NO INTENT"
  defp pill_label(:no_replicas), do: "NO REPLICAS"
  defp pill_label(other), do: other |> Atom.to_string() |> String.upcase()

  defp short_hash(s), do: if(is_binary(s), do: String.slice(s, 0, 12), else: "—")
end

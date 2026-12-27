defmodule OpsCenterWeb.BacklogLive do
  @moduledoc """
  Backlog queue UI (B-290) — the manual read/update window over the planning
  store. Lists items in leverage order with status/project/text filters; admins
  get an inline "file ticket" form. Edit + lifecycle live on the detail view
  (`BacklogItemLive`). Non-admins (user role) see read-only — the resource Ash
  policy is the real gate, the UI just hides the controls.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.InboxComponents, only: [waiting_for_you: 1]
  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1, admin?: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Planning.Assignment
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.SeedWorker
  alias OpsCenterWeb.Live.InboxActions

  require Ash.Query

  # B-5425: rows of each kind shown in the "Waiting for you" section here;
  # the Inbox page shows all of them.
  @waiting_rows 5

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        {:ok,
         socket
         |> assign(page_title: OpsCenterWeb.Nav.title(:backlog))
         |> assign(filter: "active", query: "", project: "", mission_group: "", show_new: false)
         |> assign(form_error: nil, assignee: "", people: people(), waiting_rows: @waiting_rows)
         # B-78, B-5425: questions and assignments, from the module the Inbox reads.
         |> InboxActions.assign_inbox()
         |> load_items()}
    end
  end

  # B-3140: the mission progress dashboard links here with `?project=<slug>`
  # so "full queue" means this project's queue, not the fleet-wide one.
  @impl true
  def handle_params(%{"project" => project}, _uri, socket) when is_binary(project) do
    {:noreply, socket |> assign(:project, project) |> load_items()}
  end

  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl true
  def handle_event("filter", %{"filter" => filter}, socket) do
    {:noreply, socket |> assign(:filter, filter) |> load_items()}
  end

  def handle_event("search", %{"query" => q, "project" => project} = params, socket) do
    mission_group = Map.get(params, "mission_group", socket.assigns.mission_group)
    assignee = Map.get(params, "assignee", socket.assigns.assignee)

    {:noreply,
     socket
     |> assign(query: q, project: project, mission_group: mission_group, assignee: assignee)
     |> load_items()}
  end

  def handle_event("inbox_" <> _ = event, params, socket) do
    {:noreply, InboxActions.handle(event, params, socket)}
  end

  def handle_event("toggle_new", _params, socket) do
    {:noreply, assign(socket, show_new: !socket.assigns.show_new, form_error: nil)}
  end

  # Admin-triggered backfill from the compile-baked corpus (B-295 deploy).
  # Enqueues SeedWorker, which runs Seed.seed_all/0 on the Oban leader — the
  # prod-runnable path that needs no `mix` and no repo files.
  def handle_event("backfill", _params, socket) do
    if admin?(socket.assigns.current_user) do
      case Oban.insert(SeedWorker.new(%{})) do
        {:ok, _} ->
          {:noreply,
           put_flash(
             socket,
             :info,
             "Backfill enqueued — seeding docs from the release."
           )}

        {:error, reason} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             OpsCenterWeb.ErrorMessage.message(reason, "The backfill was not queued")
           )}
      end
    else
      {:noreply, put_flash(socket, :error, "Admins only")}
    end
  end

  def handle_event("create", %{"item" => params}, socket) do
    if admin?(socket.assigns.current_user) do
      attrs = %{
        # B-5396: left out, the server gives the next number.
        number: blank_to_nil(params["number"]),
        title: params["title"],
        impact: parse_int(params["impact"]),
        complexity: parse_int(params["complexity"]),
        family: blank_to_nil(params["family"]),
        project_slugs: parse_slugs(params["project_slugs"])
      }

      case BacklogItem.create(attrs, actor: socket.assigns.current_user) do
        {:ok, item} ->
          {:noreply, push_navigate(socket, to: ~p"/backlog/#{item.number}")}

        {:error, error} ->
          {:noreply, assign(socket, form_error: humanize_error(error))}
      end
    else
      {:noreply, put_flash(socket, :error, "Admins only")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:backlog)}
      subtitle="Tickets, highest impact for the least effort first."
    >
      <:actions>
        <.button id="open-campaigns" navigate="/campaigns" variant="ghost" size="sm">
          <.icon name="hero-flag" class="size-4" /> Campaigns
        </.button>
      </:actions>
    </.page_header>

    <%!-- B-78, B-5425: questions and assignments; the Inbox page shows all of them --%>
    <.waiting_for_you
      waiting={@inbox}
      limit={@waiting_rows}
      open={@inbox_open}
      people={@inbox_people}
      error={@inbox_error}
    />

    <div class="flex flex-wrap items-center gap-2 mb-4">
      <button
        :for={
          {label, val} <- [
            {"Active", "active"},
            {"Open", "open"},
            {"Shipped", "shipped"},
            {"All", "all"}
          ]
        }
        class={["btn btn-sm", @filter == val && "btn-active", @filter != val && "btn-outline"]}
        phx-click="filter"
        phx-value-filter={val}
      >
        {label}
      </button>

      <form id="backlog-filter-form" phx-change="search" class="flex gap-2 ml-auto">
        <input
          type="text"
          name="query"
          value={@query}
          placeholder="search title/body/number…"
          phx-debounce="300"
          class="input input-sm input-bordered w-56"
        />
        <input
          type="text"
          name="project"
          value={@project}
          placeholder="project slug"
          phx-debounce="300"
          class="input input-sm input-bordered w-36"
        />
        <input
          type="text"
          name="mission_group"
          value={@mission_group}
          placeholder="mission group"
          phx-debounce="300"
          class="input input-sm input-bordered w-36"
        />
        <select
          name="assignee"
          aria-label="Assigned to"
          class="select select-sm select-bordered w-44"
        >
          <option value="" selected={@assignee == ""}>Assigned to: anyone</option>
          <option value="me" selected={@assignee == "me"}>Assigned to: me</option>
          <option value="none" selected={@assignee == "none"}>Assigned to: nobody</option>
          <option :for={{label, id} <- @people} value={id} selected={@assignee == id}>
            {label}
          </option>
        </select>
      </form>

      <button :if={admin?(@current_user)} class="btn btn-sm btn-primary" phx-click="toggle_new">
        {if @show_new, do: "Cancel", else: "+ New"}
      </button>
      <button
        :if={admin?(@current_user)}
        class="btn btn-sm btn-ghost"
        phx-click="backfill"
        data-confirm="Re-seed docs from the release's baked corpus?"
        title="Backfill from the compile-baked corpus (idempotent)"
      >
        Backfill
      </button>
    </div>

    <div :if={@show_new and admin?(@current_user)} class="cyber-card p-4 mb-4">
      <form
        id="new-ticket-form"
        phx-submit="create"
        class="grid grid-cols-2 md:grid-cols-6 gap-2 items-end"
      >
        <input
          name="item[number]"
          placeholder="Number (optional)"
          aria-label="Ticket number, for example B-123. Leave empty for the next free number."
          title="For example B-123. Leave empty for the next free number."
          pattern="B-[0-9]+"
          class="input input-sm input-bordered"
        />
        <input
          name="item[title]"
          placeholder="title"
          class="input input-sm input-bordered col-span-2 md:col-span-3"
          required
        />
        <input
          name="item[impact]"
          type="number"
          min="1"
          max="5"
          placeholder="I"
          class="input input-sm input-bordered"
        />
        <input
          name="item[complexity]"
          type="number"
          min="1"
          max="5"
          placeholder="C"
          class="input input-sm input-bordered"
        />
        <input name="item[family]" placeholder="family (epic)" class="input input-sm input-bordered" />
        <%!-- B-5431: a new ticket names at least one mission --%>
        <input
          name="item[project_slugs]"
          placeholder="missions (slugs, comma-separated)"
          aria-label="Missions this ticket is about: one slug or several, separated by commas"
          title="Required. One mission slug, or several separated by commas."
          required
          class="input input-sm input-bordered col-span-2 md:col-span-2"
        />
        <button class="btn btn-sm btn-primary" type="submit">File</button>
      </form>
      <p :if={@form_error} id="new-ticket-error" role="alert" class="text-error text-xs mt-2">
        {@form_error}
      </p>
    </div>

    <div :if={@items != []} class="overflow-x-auto">
      <table class="table table-sm">
        <thead>
          <tr class="text-xs uppercase tracking-wider text-base-content/50">
            <th>#</th>
            <th>I</th>
            <th>C</th>
            <th>Status</th>
            <th>Family</th>
            <th>Projects</th>
            <th>Assignee</th>
            <th>Title</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={item <- @items} id={"backlog-row-#{item.number}"} class="hover">
            <td>
              <.link navigate={~p"/backlog/#{item.number}"} class="font-mono text-xs text-primary">
                {item.number}
              </.link>
            </td>
            <td class="font-mono text-xs">{item.impact || "—"}</td>
            <td class="font-mono text-xs">{item.complexity || "—"}</td>
            <td><span class={status_class(item.status)}>{item.status}</span></td>
            <td class="text-xs text-base-content/60">{item.family || "—"}</td>
            <td class="text-xs">{project_slugs(item)}</td>
            <td class="text-xs">{assignee_label(item)}</td>
            <td class="text-xs">{item.title}</td>
          </tr>
        </tbody>
      </table>
    </div>
    <.empty_state :if={@items == []} message="No matching backlog items" icon_name="hero-inbox" />
    """
  end

  defp load_items(socket) do
    actor = socket.assigns.current_user
    q = String.trim(socket.assigns.query)
    project = String.trim(socket.assigns.project)
    mission_group = String.trim(socket.assigns.mission_group)

    query =
      BacklogItem
      |> status_filter(socket.assigns.filter)
      |> text_filter(q)
      |> project_filter(project)
      |> mission_group_filter(mission_group)
      |> assignee_filter(socket.assigns.assignee, actor)
      |> Ash.Query.sort(impact: :desc, complexity: :asc, number: :asc)
      |> Ash.Query.limit(300)
      |> Ash.Query.load([:projects, :assignee_email])

    assign(socket, :items, safe(SafeRead.read(query, actor: actor)))
  end

  defp status_filter(query, "active"), do: Ash.Query.filter(query, status != :shipped)
  defp status_filter(query, "all"), do: query

  defp status_filter(query, status) do
    Ash.Query.filter(query, status == ^String.to_existing_atom(status))
  end

  defp text_filter(query, ""), do: query

  defp text_filter(query, q) do
    Ash.Query.filter(
      query,
      fragment("? ILIKE '%' || ? || '%'", title, ^q) or
        fragment("? ILIKE '%' || ? || '%'", body, ^q) or
        fragment("? ILIKE '%' || ? || '%'", number, ^q)
    )
  end

  defp project_filter(query, ""), do: query
  defp project_filter(query, slug), do: Ash.Query.filter(query, exists(projects, slug == ^slug))

  # B-311: transitive product-family facet — tickets whose related Project is in
  # the given mission group. Distinct from the epic `family` attribute.
  defp mission_group_filter(query, ""), do: query

  defp mission_group_filter(query, group) do
    Ash.Query.filter(query, exists(projects, mission_group == ^group))
  end

  # B-5425: "me", "none", or a user id from the list of people.
  defp assignee_filter(query, "me", actor), do: Ash.Query.filter(query, assignee_id == ^actor.id)
  defp assignee_filter(query, "none", _actor), do: Ash.Query.filter(query, is_nil(assignee_id))

  defp assignee_filter(query, value, _actor) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> Ash.Query.filter(query, assignee_id == ^id)
      :error -> query
    end
  end

  # Everyone a ticket can be assigned to. The page is for fleet operators,
  # who read every ticket and so every assignee.
  defp people do
    # authz: labels for a filter on a staff-only page.
    Assignment.query()
    |> SafeRead.read(authorize?: false)
    |> safe()
    |> Enum.map(&{to_string(&1.email), &1.id})
    |> Enum.sort()
  end

  defp assignee_label(%{assignee_email: nil}), do: "—"

  defp assignee_label(%{assignee_email: email, assignee_agent: agent}) when is_binary(agent) and agent != "",
    do: "#{email} / #{agent}"

  defp assignee_label(%{assignee_email: email}), do: to_string(email)

  defp safe({:ok, rows}), do: rows
  defp safe(_), do: []

  defp project_slugs(%{projects: projects}) when is_list(projects) do
    Enum.map_join(projects, ", ", & &1.slug)
  end

  defp project_slugs(_), do: "—"

  defp status_class(status) do
    [
      "badge badge-xs font-mono",
      status == :open && "badge-info",
      status == :shipped && "badge-success",
      status == :superseded && "badge-ghost",
      status in [:partial, :implemented_local] && "badge-warning",
      status == :deferred && "badge-ghost"
    ]
  end

  defp parse_int(nil), do: nil
  defp parse_int(""), do: nil

  defp parse_int(s) do
    case Integer.parse(s) do
      {n, _} -> n
      _ -> nil
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(s), do: if(String.trim(s) == "", do: nil, else: String.trim(s))

  defp parse_slugs(nil), do: []

  defp parse_slugs(s) do
    s
    |> String.split([",", " "], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # B-5396: a sentence that names the field; never inspect output.
  defp humanize_error(error), do: OpsCenterWeb.ErrorMessage.message(error)
end

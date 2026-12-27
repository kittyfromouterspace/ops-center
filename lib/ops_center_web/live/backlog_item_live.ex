defmodule OpsCenterWeb.BacklogItemLive do
  @moduledoc """
  Backlog item detail + edit (B-290). Renders the ticket body, metadata, and
  activity trail. Admins get an edit form (title/scores/family/body/projects)
  and the lifecycle actions (ship/defer/reopen/supersede) from B-288. Non-admins
  read only — the Ash policy enforces it; the UI hides the controls.

  B-5425: the page opens for anyone who can read the ticket (the read policy
  of B-5423 is the guard; a ticket the user may not read is "not found"), so
  an Inbox row leads somewhere for a mission user too. It shows who asked and
  who is on it; an admin, the requester and the assignee can change the
  assignee, and the requester can comment.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.InboxComponents, only: [state_label: 1]
  import OpsCenterWeb.Live.AuthHelpers, only: [admin?: 1]

  alias OpsCenter.Accounts.User
  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Inbox
  alias OpsCenter.Planning.Validations.AskablePerson
  alias OpsCenterWeb.ErrorMessage

  require Ash.Query

  @impl true
  def mount(%{"number" => number}, _session, socket) do
    user = socket.assigns.current_user

    {:ok,
     socket
     |> assign(page_title: number, number: number, editing: false, action_error: nil)
     |> assign(
       people: people(user),
       comment_error: nil,
       comment_form: comment_form(),
       # The Backlog list is for fleet operators; anyone else came from the Inbox.
       back:
         if(can?(user, :fleet),
           do: {"/backlog", "Back to backlog"},
           else: {"/inbox", "Back to inbox"}
         )
     )
     |> load_item()}
  end

  @impl true
  def handle_event("edit", _params, socket), do: {:noreply, assign(socket, editing: true, action_error: nil)}

  def handle_event("cancel_edit", _params, socket), do: {:noreply, assign(socket, editing: false)}

  def handle_event("save", %{"item" => params}, socket) do
    admin_guard(socket, fn ->
      attrs = %{
        title: params["title"],
        impact: parse_int(params["impact"]),
        complexity: parse_int(params["complexity"]),
        family: blank_to_nil(params["family"]),
        body: params["body"],
        project_slugs: parse_slugs(params["project_slugs"])
      }

      run(socket, &BacklogItem.update(socket.assigns.item, attrs, actor: &1), "Saved.", editing: false)
    end)
  end

  def handle_event("ship", %{"summary" => summary}, socket) do
    admin_guard(socket, fn ->
      run(
        socket,
        &BacklogItem.ship(socket.assigns.item, %{summary: summary}, actor: &1),
        "#{socket.assigns.number} is shipped."
      )
    end)
  end

  def handle_event("defer", _params, socket) do
    admin_guard(socket, fn ->
      run(
        socket,
        &BacklogItem.defer(socket.assigns.item, %{}, actor: &1),
        "#{socket.assigns.number} is deferred."
      )
    end)
  end

  def handle_event("reopen", _params, socket) do
    admin_guard(socket, fn ->
      run(
        socket,
        &BacklogItem.reopen(socket.assigns.item, %{}, actor: &1),
        "#{socket.assigns.number} is open again."
      )
    end)
  end

  def handle_event("supersede", %{"target" => target}, socket) do
    admin_guard(socket, fn ->
      run(
        socket,
        &BacklogItem.supersede(socket.assigns.item, %{superseded_by: target}, actor: &1),
        "#{socket.assigns.number} is superseded by #{target}."
      )
    end)
  end

  # B-78: keeps the typed text on the server, so a refusal does not lose it
  # and a save can empty the field.
  def handle_event("comment_changed", %{"comment" => params}, socket) do
    {:noreply, assign(socket, comment_error: nil, comment_form: comment_form(params))}
  end

  # B-5425: an admin, the requester or the assignee changes the assignee.
  def handle_event("assign", %{"assign" => %{"to" => to}}, socket) do
    guard(socket, socket.assigns.can_assign, fn ->
      run(
        socket,
        &BacklogItem.assign(socket.assigns.item, to, %{}, actor: &1),
        "#{socket.assigns.number} is assigned to #{to}."
      )
    end)
  end

  def handle_event("unassign", _params, socket) do
    guard(socket, socket.assigns.can_assign, fn ->
      run(
        socket,
        &BacklogItem.unassign(socket.assigns.item, %{}, actor: &1),
        "#{socket.assigns.number} is assigned to nobody."
      )
    end)
  end

  def handle_event("comment", %{"comment" => params}, socket) do
    guard(socket, socket.assigns.can_comment, fn ->
      # Asking a named person is for admins; the requester only comments.
      ask = if admin?(socket.assigns.current_user), do: blank_to_nil(params["ask_user_id"])
      attrs = %{comment: params["text"], ask_user_id: ask}

      case BacklogItem.comment_from_page(socket.assigns.item, attrs, actor: socket.assigns.current_user) do
        {:ok, _} ->
          {:noreply, socket |> assign(comment_error: nil, comment_form: comment_form()) |> load_item()}

        {:error, error} ->
          {:noreply,
           assign(socket,
             comment_error: ErrorMessage.message(error),
             comment_form: comment_form(params)
           )}
      end
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title={"Backlog · #{@number}"} subtitle="Planning store // Ticket detail" />

    <div :if={@item == nil} class="cyber-card p-8 text-center">
      <p class="text-base-content/40">{@number} not found</p>
      <.link navigate={elem(@back, 0)} class="btn btn-sm btn-outline mt-4">{elem(@back, 1)}</.link>
    </div>

    <div :if={@item != nil}>
      <div class="flex flex-wrap items-center gap-3 mb-4">
        <span class={status_class(@item.status)}>{@item.status}</span>
        <span class="text-xs font-mono text-base-content/60">
          I={@item.impact || "?"} · C={@item.complexity || "?"}
        </span>
        <span :if={@item.family} class="badge badge-sm badge-outline">{@item.family}</span>
        <span :for={p <- @item.projects} class="badge badge-sm badge-primary">{p.slug}</span>
        <.link navigate={elem(@back, 0)} class="btn btn-xs btn-ghost ml-auto">Back</.link>
      </div>

      <h2 class="text-lg font-bold mb-1">{@item.title}</h2>
      <p :if={@item.superseded_by} class="text-xs text-warning mb-2">
        Superseded by {@item.superseded_by}
      </p>
      <p :if={@item.dependencies != []} class="text-xs text-base-content/50 mb-3">
        Depends on: {Enum.join(@item.dependencies, ", ")}
      </p>

      <p :if={@action_error} class="text-error text-xs mb-3">{@action_error}</p>

      <%!-- B-5425: who asked, who is asked to do it --%>
      <div id="ticket-people" class="cyber-card p-4 mb-4 text-sm">
        <dl class="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1">
          <dt class="text-base-content/70">Requested by</dt>
          <dd>{@item.requester_email || "—"}</dd>
          <dt class="text-base-content/70">Assigned to</dt>
          <dd>
            {@item.assignee_email || "Nobody"}
            <span :if={@item.assignee_agent}>/ {@item.assignee_agent}</span>
          </dd>
          <dt class="text-base-content/70">State</dt>
          <dd>
            {state_label(@item.assignment_state)}
            <.status_badge :if={@item.needs_triage} status={:warning} label="Needs triage" />
          </dd>
        </dl>
        <div :if={@can_assign} class="flex flex-wrap items-end gap-2 mt-3">
          <form id="ticket-assign-form" phx-submit="assign" class="flex flex-wrap items-end gap-2">
            <label class="text-xs">
              Assign to
              <select name="assign[to]" required class="select select-sm select-bordered">
                <option value="">Choose a person</option>
                <option :for={label <- @assign_people} value={label}>{label}</option>
              </select>
            </label>
            <.button type="submit" size="sm">Assign</.button>
          </form>
          <.button
            :if={@item.assignee_id}
            id="ticket-unassign"
            size="sm"
            variant="ghost"
            phx-click="unassign"
          >
            Clear the assignment
          </.button>
        </div>
      </div>

      <%!-- Admin edit form --%>
      <div :if={@editing and admin?(@current_user)} class="cyber-card p-4 mb-4">
        <form phx-submit="save" class="flex flex-col gap-2">
          <input name="item[title]" value={@item.title} class="input input-sm input-bordered" />
          <div class="flex gap-2">
            <input
              name="item[impact]"
              type="number"
              min="1"
              max="5"
              value={@item.impact}
              class="input input-sm input-bordered w-20"
              placeholder="I"
            />
            <input
              name="item[complexity]"
              type="number"
              min="1"
              max="5"
              value={@item.complexity}
              class="input input-sm input-bordered w-20"
              placeholder="C"
            />
            <input
              name="item[family]"
              value={@item.family}
              class="input input-sm input-bordered"
              placeholder="family"
            />
            <input
              name="item[project_slugs]"
              value={Enum.map_join(@item.projects, ", ", & &1.slug)}
              class="input input-sm input-bordered flex-1"
              placeholder="projects"
            />
          </div>
          <textarea
            name="item[body]"
            class="textarea textarea-bordered w-full font-mono text-xs h-96 bg-base-200"
          ><%= @item.body %></textarea>
          <div class="flex gap-2">
            <button class="btn btn-sm btn-primary" type="submit">Save</button>
            <button class="btn btn-sm btn-ghost" type="button" phx-click="cancel_edit">Cancel</button>
          </div>
        </form>
      </div>

      <div :if={!@editing} class="cyber-card p-5 mb-4">
        <div class="flex items-center justify-between mb-3">
          <h3 class="font-bold text-sm tracking-wider uppercase text-primary/80">Body</h3>
          <button :if={admin?(@current_user)} class="btn btn-xs btn-outline" phx-click="edit">
            Edit
          </button>
        </div>
        <pre class="whitespace-pre-wrap text-xs bg-base-200 p-4 rounded-lg overflow-auto max-h-[600px] font-mono text-base-content/80">{@item.body || "No body"}</pre>
      </div>

      <%!-- Admin lifecycle controls --%>
      <div :if={admin?(@current_user) and !@editing} class="cyber-card p-4 mb-4 flex flex-col gap-3">
        <h3 class="font-bold text-xs uppercase tracking-wider text-base-content/50">Lifecycle</h3>
        <form :if={@item.status != :shipped} phx-submit="ship" class="flex gap-2">
          <input
            name="summary"
            placeholder="shipped-log narrative (required)"
            class="input input-sm input-bordered flex-1"
            required
          />
          <button class="btn btn-sm btn-success" type="submit">Ship</button>
        </form>
        <%!-- B-5399: each asks first and names the ticket; only what fits the status is offered. --%>
        <form :if={@item.status != :superseded} phx-submit="supersede" class="flex gap-2">
          <input
            name="target"
            placeholder="B-NNN"
            aria-label="Ticket that replaces this one"
            class="input input-sm input-bordered w-32"
            required
          />
          <.button
            id="ticket-supersede"
            variant="danger"
            size="sm"
            type="submit"
            confirm={"Supersede #{@number}? It closes as replaced by the ticket you entered."}
          >
            Supersede
          </.button>
        </form>
        <div class="flex gap-2">
          <.button
            :if={@item.status not in [:deferred, :shipped, :superseded]}
            id="ticket-defer"
            variant="ghost"
            size="sm"
            phx-click="defer"
            confirm={"Defer #{@number}? It leaves the active queue until someone reopens it."}
          >
            Defer
          </.button>
          <.button
            :if={@item.status in [:deferred, :shipped, :superseded]}
            id="ticket-reopen"
            variant="ghost"
            size="sm"
            phx-click="reopen"
            confirm={"Reopen #{@number}? It goes back to the active queue as open."}
          >
            Reopen
          </.button>
        </div>
      </div>

      <%!-- B-78: comment, and optionally ask one person --%>
      <div :if={@can_comment and !@editing} id="ticket-comment" class="cyber-card p-4 mb-4">
        <h3 class="font-bold text-sm mb-2">Comment</h3>
        <.form
          for={@comment_form}
          id="ticket-comment-form"
          phx-change="comment_changed"
          phx-submit="comment"
        >
          <.input
            field={@comment_form[:text]}
            type="textarea"
            label="Your comment"
            rows="4"
            maxlength="10000"
            phx-debounce="300"
            required
          />
          <.input
            :if={@people != []}
            field={@comment_form[:ask_user_id]}
            type="select"
            label="Ask for an answer (optional)"
            prompt="Nobody"
            options={@people}
          />
          <p :if={@comment_error} id="ticket-comment-error" class="text-error text-sm mb-2">
            {@comment_error}
          </p>
          <p class="text-xs text-base-content/70 mb-3">
            Everyone who can see tickets can read this, agents included{if @item.external_key,
              do: ", and it is copied to #{@item.external_key}"}. Don't write passwords or private matters here.
          </p>
          <.button type="submit" size="sm">Add comment</.button>
        </.form>
      </div>

      <div :if={@activities != []} id="ticket-activity" class="cyber-card p-4">
        <h3 class="font-bold text-xs uppercase tracking-wider text-base-content/50 mb-3">Activity</h3>
        <ul class="flex flex-col gap-1">
          <li :for={a <- @activities} class="text-xs text-base-content/70 flex gap-2">
            <span class="badge badge-xs">{a.action}</span>
            <span class="text-base-content/40 font-mono">{format_dt(a.inserted_at)}</span>
            <span class="text-base-content/50">{actor_label(a)}</span>
            <span :if={asked = @asked[a.metadata["asked_user_id"]]} class="font-bold">asked {asked}</span>
            <span class="whitespace-pre-wrap break-words min-w-0">{a.summary}</span>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  # --- helpers ---

  defp load_item(socket) do
    actor = socket.assigns.current_user

    case BacklogItem.by_number(socket.assigns.number, actor: actor, load: [:projects]) do
      {:ok, item} ->
        activities = safe(BacklogActivity.for_item(item.id, actor: actor, load: [:actor_email]))
        can_assign = admin?(actor) or actor.id in [item.requester_id, item.assignee_id]

        assign(socket,
          item: item,
          activities: activities,
          asked: asked(activities, actor),
          can_assign: can_assign,
          can_comment: admin?(actor) or actor.id == item.requester_id,
          assign_people: if(can_assign, do: Inbox.candidates(item, actor), else: [])
        )

      _ ->
        assign(socket,
          item: nil,
          activities: [],
          asked: %{},
          can_assign: false,
          can_comment: false,
          assign_people: []
        )
    end
  end

  defp guard(_socket, true, fun) when is_function(fun, 0), do: fun.()

  defp guard(socket, _allowed, _fun), do: {:noreply, put_flash(socket, :error, "You cannot change this ticket.")}

  defp comment_form(params \\ %{}), do: to_form(params, as: :comment)

  # Who this user can ask, as select options. Only admins get the form.
  defp people(user) do
    if admin?(user),
      do:
        user
        |> AskablePerson.query()
        |> SafeRead.read(actor: user)
        |> safe()
        |> Enum.map(&{to_string(&1.email), &1.id}),
      else: []
  end

  # The email of everyone asked on this ticket, by user id.
  defp asked(activities, actor) do
    case for %{metadata: %{"asked_user_id" => id}} <- activities, uniq: true, do: id do
      [] ->
        %{}

      ids ->
        User
        |> Ash.Query.filter(id in ^ids)
        |> SafeRead.read(actor: actor)
        |> safe()
        |> Map.new(&{&1.id, &1.email})
    end
  end

  defp admin_guard(socket, fun) do
    if admin?(socket.assigns.current_user),
      do: fun.(),
      else: {:noreply, put_flash(socket, :error, "Admins only")}
  end

  # Runs an Ash action returning {:ok, _} | {:error, _}, reloads, sets flash.
  defp run(socket, action_fun, done, extra_assigns \\ []) do
    case action_fun.(socket.assigns.current_user) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(extra_assigns)
         |> assign(action_error: nil)
         |> load_item()
         |> put_flash(:info, done)}

      {:error, error} ->
        {:noreply, assign(socket, action_error: ErrorMessage.message(error))}
    end
  end

  defp safe({:ok, rows}), do: rows
  defp safe(_), do: []

  defp status_class(status) do
    [
      "badge font-mono",
      status == :open && "badge-info",
      status == :shipped && "badge-success",
      status == :superseded && "badge-ghost",
      status in [:partial, :implemented_local] && "badge-warning",
      status == :deferred && "badge-ghost"
    ]
  end

  defp format_dt(nil), do: "—"
  defp format_dt(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")

  # Rows written by the importer or a background job have no actor; say so
  # rather than leaving a blank column that reads as "unknown person".
  defp actor_label(%{actor_email: email}) when not is_nil(email), do: to_string(email)
  defp actor_label(_), do: "system"

  defp parse_int(nil), do: nil
  defp parse_int(""), do: nil

  defp parse_int(s) do
    case Integer.parse(to_string(s)) do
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
end

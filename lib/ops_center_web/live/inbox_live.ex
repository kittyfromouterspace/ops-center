defmodule OpsCenterWeb.InboxLive do
  @moduledoc """
  The Inbox (B-5425): what is waiting for the signed-in person, what they
  sent, and a form to send a ticket to a mission. Open to every role; every
  read and write runs as the user, so the ticket policies decide what shows
  and what is allowed (B-5422, B-5423).

  `?tab=sent` is the "Sent by me" tab. `?new=1` opens the form, and
  `&mission=<slug>` chooses the mission in it.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.InboxComponents

  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Inbox
  alias OpsCenterWeb.ErrorMessage
  alias OpsCenterWeb.Live.InboxActions

  @tabs [waiting: "Waiting for you", sent: "Sent by me"]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(page_title: OpsCenterWeb.Nav.title(:inbox), tabs: @tabs)
     |> assign(missions: Inbox.missions(socket.assigns.current_user))
     |> assign(sending: false, send_error: nil, sent_number: nil, people: [])
     |> assign(send_form: send_form(%{}))
     |> InboxActions.assign_inbox()
     |> load_sent()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = assign(socket, :tab, tab_param(params, @tabs))

    socket =
      if params["new"] == "1" do
        open_form(socket, %{"project" => params["mission"] || ""})
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("inbox_" <> _ = event, params, socket) do
    {:noreply, InboxActions.handle(event, params, socket)}
  end

  def handle_event("send_open", _params, socket), do: {:noreply, open_form(socket, %{})}

  def handle_event("send_close", _params, socket) do
    {:noreply, assign(socket, sending: false, send_error: nil)}
  end

  # Keeps what was typed on the server and offers the people of the mission.
  def handle_event("send_changed", %{"ticket" => params}, socket) do
    {:noreply, socket |> assign(send_error: nil, send_form: send_form(params)) |> load_people(params)}
  end

  def handle_event("send_ticket", %{"ticket" => params}, socket) do
    input =
      Map.reject(
        %{
          title: params["title"],
          body: blank_to_nil(params["body"]),
          project: params["project"],
          to: blank_to_nil(params["to"])
        },
        fn {_key, value} -> is_nil(value) end
      )

    case BacklogItem.submit(input, actor: socket.assigns.current_user) do
      {:ok, item} ->
        {:noreply,
         socket
         |> assign(sending: false, send_error: nil, sent_number: item.number)
         |> assign(send_form: send_form(%{}))
         |> InboxActions.reload()
         |> load_sent()}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(sending: true, send_error: ErrorMessage.message(error))
         |> assign(send_form: send_form(params))
         |> load_people(params)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:inbox)}
      subtitle="Questions for you, tickets assigned to you, and tickets you sent."
    >
      <:actions>
        <.button id="send-ticket-open" size="sm" variant="primary" phx-click="send_open">
          <.icon name="hero-paper-airplane" class="size-4" /> Send a ticket
        </.button>
      </:actions>
    </.page_header>

    <p :if={@sent_number} id="send-ticket-done" role="status" class="alert alert-info mb-4">
      <span>
        Your ticket is sent. Its number is <.link
          navigate={~p"/backlog/#{@sent_number}"}
          class="link font-mono"
        >{@sent_number}</.link>.
      </span>
    </p>

    <div :if={@sending and @missions == []} id="send-ticket-none" class="cyber-card p-4 mb-4 text-sm">
      You can send a ticket once you are a member of a mission. Ask an owner of the mission to add you.
    </div>

    <div :if={@sending and @missions != []} class="cyber-card p-4 mb-4">
      <h2 class="font-bold text-sm mb-2">Send a ticket</h2>
      <.form
        for={@send_form}
        id="send-ticket-form"
        phx-change="send_changed"
        phx-submit="send_ticket"
      >
        <.input
          field={@send_form[:project]}
          type="select"
          label="Mission"
          prompt="Choose a mission"
          options={Enum.map(@missions, &{&1.name || &1.slug, &1.slug})}
          required
        />
        <.input field={@send_form[:title]} type="text" label="Title" maxlength="200" required />
        <.input
          field={@send_form[:body]}
          type="textarea"
          label="Description"
          rows="6"
          maxlength="50000"
          phx-debounce="300"
        />
        <.input
          field={@send_form[:to]}
          type="select"
          label="Send to (optional)"
          prompt="The mission's ticket owner"
          options={@people}
        />
        <p :if={@send_error} id="send-ticket-error" role="alert" class="text-error text-sm mb-2">
          {@send_error}
        </p>
        <p class="text-xs text-base-content/70 mb-3">
          Everyone who can see the mission's tickets can read this, agents included. Don't write passwords or private matters here.
        </p>
        <div class="flex gap-2">
          <.button type="submit" size="sm" variant="primary">Send</.button>
          <.button type="button" size="sm" variant="ghost" phx-click="send_close">Cancel</.button>
        </div>
      </.form>
    </div>

    <.page_tabs path="/inbox" tabs={@tabs} active={@tab} />

    <.waiting_for_you
      :if={@tab == :waiting}
      waiting={@inbox}
      show_empty
      open={@inbox_open}
      people={@inbox_people}
      error={@inbox_error}
    />

    <section :if={@tab == :sent} id="inbox-sent" class="cyber-card p-4">
      <.empty_state
        :if={@sent == []}
        message="You have not sent a ticket that is still open."
        icon_name="hero-paper-airplane"
      />
      <ul :if={@sent != []} class="space-y-2">
        <li :for={t <- @sent} id={"sent-#{t.number}"} class="text-sm">
          <.link navigate={~p"/backlog/#{t.number}"} class="block hover:text-primary">
            <span class="font-mono text-primary">{t.number}</span>
            {t.title}
            <span class="block text-xs text-base-content/70">
              {sent_to(t)} · {state_label(t.assignment_state)}
              <span :if={t.needs_triage}>· Needs triage</span> · <.time at={t.inserted_at} />
            </span>
          </.link>
        </li>
      </ul>
    </section>
    """
  end

  defp open_form(socket, params) do
    socket
    |> assign(sending: true, send_error: nil, sent_number: nil, send_form: send_form(params))
    |> load_people(params)
  end

  defp send_form(params), do: to_form(params, as: :ticket)

  defp load_sent(socket), do: assign(socket, :sent, Inbox.sent(socket.assigns.current_user))

  # The people of the chosen mission, when it is one the user may send to.
  defp load_people(socket, params) do
    mission = Enum.find(socket.assigns.missions, &(&1.slug == params["project"]))

    people =
      if mission, do: Inbox.candidates(mission, socket.assigns.current_user), else: []

    assign(socket, :people, people)
  end

  defp sent_to(%{assignee_email: nil}), do: "Nobody yet"

  defp sent_to(%{assignee_email: email, assignee_agent: agent}) when is_binary(agent) and agent != "",
    do: "#{email} / #{agent}"

  defp sent_to(%{assignee_email: email}), do: to_string(email)

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(text), do: if(String.trim(text) == "", do: nil, else: String.trim(text))
end

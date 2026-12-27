defmodule OpsCenterWeb.InboxComponents do
  @moduledoc """
  "Waiting for you" (B-5425): the questions asked of the signed-in person and
  the tickets assigned to them, as one section. The Inbox page shows all of
  it; the Backlog page shows it compact at the top (`limit` rows per kind and
  a link to the Inbox when there are more).

  The data is `OpsCenter.Planning.Inbox.waiting/2`. The buttons send the
  events `OpsCenterWeb.Live.InboxActions` handles, so a page that renders
  this section delegates its `inbox_*` events there.
  """
  use OpsCenterWeb, :html

  attr :waiting, :map, required: true, doc: "`Inbox.waiting/2`: %{questions:, assigned:}"
  attr :limit, :integer, default: nil, doc: "rows shown per kind; nil shows all"
  attr :show_empty, :boolean, default: false, doc: "render the section when nothing waits"
  attr :open, :any, default: nil, doc: "`{:decline | :hand_on, number}`: the form that is open"
  attr :people, :list, default: [], doc: "e-mail labels offered by the open Hand on form"
  attr :error, :string, default: nil

  def waiting_for_you(assigns) do
    questions = assigns.waiting.questions
    assigned = assigns.waiting.assigned
    limit = assigns.limit

    assigns =
      assign(assigns,
        questions: if(limit, do: Enum.take(questions, limit), else: questions),
        assigned: if(limit, do: Enum.take(assigned, limit), else: assigned),
        empty?: questions == [] and assigned == [],
        more?: limit != nil and (length(questions) > limit or length(assigned) > limit)
      )

    ~H"""
    <section :if={@show_empty or not @empty?} id="waiting-for-you" class="cyber-card p-4 mb-4">
      <h2 class="font-bold text-sm mb-2">Waiting for you</h2>

      <.empty_state :if={@empty?} message="Nothing is waiting for you." icon_name="hero-inbox" />

      <p :if={@error} id="waiting-error" role="alert" class="text-error text-sm mb-2">{@error}</p>

      <div :if={@questions != []} id="waiting-questions" class="mb-4">
        <h3 class="text-xs font-bold text-base-content/70 mb-1">Questions</h3>
        <ul class="space-y-2">
          <li :for={q <- @questions} id={"question-#{q.id}"}>
            <.link
              navigate={"/backlog/#{q.item_number}#ticket-comment"}
              class="block text-sm hover:text-primary"
            >
              <span class="font-mono text-primary">{q.item_number}</span>
              {q.item_title}
              <span class="block line-clamp-2 text-base-content/80">{q.summary}</span>
              <span class="block text-xs text-base-content/70">
                Asked by {q.actor_email || "system"} · <.time at={q.inserted_at} />
              </span>
            </.link>
          </li>
        </ul>
      </div>

      <div :if={@assigned != []} id="waiting-assigned">
        <h3 class="text-xs font-bold text-base-content/70 mb-1">Assigned to you</h3>
        <ul class="space-y-3">
          <li :for={t <- @assigned} id={"assigned-#{t.number}"} class="text-sm">
            <div class="flex flex-wrap items-start gap-2">
              <.link navigate={ticket_href(t)} class="min-w-0 flex-1 hover:text-primary">
                <span class="font-mono text-primary">{t.number}</span>
                {t.title}
                <.status_badge :if={t.question_waiting} status={:warning} label="Question waiting" />
                <.status_badge
                  :if={t.assignment_state == :accepted}
                  status={:ok}
                  label="Accepted"
                />
                <span class="block text-xs text-base-content/70">
                  {missions(t)} · Sent by {sender(t)} · <.time at={t.assigned_at} />
                </span>
              </.link>
              <span class="flex gap-1">
                <.button
                  :if={t.assignment_state == :pending}
                  id={"accept-#{t.number}"}
                  size="xs"
                  variant="primary"
                  phx-click="inbox_accept"
                  phx-value-number={t.number}
                >
                  Accept
                </.button>
                <.button
                  id={"decline-#{t.number}"}
                  size="xs"
                  variant="ghost"
                  phx-click="inbox_open"
                  phx-value-form="decline"
                  phx-value-number={t.number}
                >
                  Decline
                </.button>
                <.button
                  id={"hand-on-#{t.number}"}
                  size="xs"
                  variant="ghost"
                  phx-click="inbox_open"
                  phx-value-form="hand_on"
                  phx-value-number={t.number}
                >
                  Hand on
                </.button>
              </span>
            </div>

            <form
              :if={@open == {:decline, t.number}}
              id="decline-form"
              phx-submit="inbox_decline"
              class="flex flex-wrap items-end gap-2 mt-2"
            >
              <input type="hidden" name="decline[number]" value={t.number} />
              <label class="flex-1 text-xs">
                Why are you declining {t.number}?
                <input
                  name="decline[reason]"
                  maxlength="10000"
                  required
                  class="input input-sm input-bordered w-full"
                />
              </label>
              <.button type="submit" size="sm" variant="danger">Decline</.button>
              <.button type="button" size="sm" variant="ghost" phx-click="inbox_close">
                Cancel
              </.button>
            </form>

            <form
              :if={@open == {:hand_on, t.number}}
              id="hand-on-form"
              phx-submit="inbox_hand_on"
              class="flex flex-wrap items-end gap-2 mt-2"
            >
              <input type="hidden" name="hand_on[number]" value={t.number} />
              <label class="text-xs">
                Hand {t.number} on to
                <select name="hand_on[to]" required class="select select-sm select-bordered">
                  <option value="">Choose a person</option>
                  <option :for={label <- @people} value={label}>{label}</option>
                </select>
              </label>
              <label class="flex-1 text-xs">
                Note (optional)
                <input
                  name="hand_on[note]"
                  maxlength="10000"
                  class="input input-sm input-bordered w-full"
                />
              </label>
              <.button type="submit" size="sm" variant="primary">Hand on</.button>
              <.button type="button" size="sm" variant="ghost" phx-click="inbox_close">
                Cancel
              </.button>
            </form>
          </li>
        </ul>
      </div>

      <p :if={@more?} class="mt-3 text-sm">
        <.link navigate="/inbox" class="link link-hover">Open inbox</.link>
      </p>
    </section>
    """
  end

  @doc "An assignment state in words."
  def state_label(:pending), do: "Pending"
  def state_label(:accepted), do: "Accepted"
  def state_label(:declined), do: "Declined"
  def state_label(_), do: "Not assigned"

  # A ticket that also carries a question opens at the comment box.
  defp ticket_href(%{question_waiting: true, number: number}), do: "/backlog/#{number}#ticket-comment"

  defp ticket_href(%{number: number}), do: "/backlog/#{number}"

  defp missions(%{projects: [_ | _] = projects}), do: Enum.map_join(projects, ", ", & &1.slug)
  defp missions(_ticket), do: "No mission"

  defp sender(ticket) do
    case Map.get(ticket, :assigned_by_email) || Map.get(ticket, :requester_email) do
      nil -> "system"
      email -> to_string(email)
    end
  end
end

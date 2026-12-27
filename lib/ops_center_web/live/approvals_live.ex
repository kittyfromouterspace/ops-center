defmodule OpsCenterWeb.ApprovalsLive do
  @moduledoc """
  Core's approvals screen (B-5057, epic B-5056 "Agents"). Admin-only.

  Native sections are `AgentActionProposal`s, decided through
  `OpsCenter.Approvals` with the human as actor:

    * waiting: approve, reject (reason required) or approve & dispatch;
    * approved but not dispatched: dispatch;
    * moot (the triggering alert resolved since): reject in one click.

  When a coding-agent service is configured (the Agents add-on), its gate
  cards and held pull requests appear too. They are decided over core's own
  credential, with the human named in the body. If the service is
  unreachable a banner says so, and the native sections are unaffected.

  The page refreshes on every `:approvals` broadcast (proposal decisions
  and the service's `POST /api/v1/approvals/notify`). Add-on cards can also
  time out on the service side, with no broadcast, so the page also polls
  every 15 s while the service is configured.
  """
  use OpsCenterWeb, :live_view

  alias OpsCenter.Approvals
  alias OpsCenter.Integrations.CodingAgent
  alias OpsCenter.PubSub.Broadcaster

  @poll_ms 15_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Broadcaster.subscribe(:approvals)
      if CodingAgent.configured?(), do: :timer.send_interval(@poll_ms, :poll)
    end

    {:ok,
     socket
     |> assign(:page_title, OpsCenterWeb.Nav.title(:approvals))
     |> assign(:active_tab, :approvals)
     |> assign(:decide_error, nil)
     |> load()}
  end

  @impl true
  def handle_info({:approvals, _payload}, socket), do: {:noreply, load(socket)}
  def handle_info(:poll, socket), do: {:noreply, load(socket)}
  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_event("decide", %{"proposal_id" => id, "decision" => decision} = params, socket) do
    user = socket.assigns.current_user
    reason = String.trim(params["reason"] || "")

    if reason == "" do
      # B-5396: said next to the form it belongs to; a flash was easy to miss.
      error = {id, "Give a reason. It is recorded with the decision."}
      {:noreply, assign(socket, :decide_error, error)}
    else
      result =
        case decision do
          "approve" -> Approvals.approve(id, reason, user)
          "reject" -> Approvals.reject(id, reason, user)
          "approve_dispatch" -> Approvals.approve_and_dispatch(id, reason, user)
          _ -> {:error, "unknown decision"}
        end

      {:noreply, socket |> assign(:decide_error, nil) |> report(result, done_text(decision)) |> load()}
    end
  end

  def handle_event("dispatch", %{"id" => id}, socket) do
    result = Approvals.dispatch(id, socket.assigns.current_user)
    {:noreply, socket |> report(result, "Dispatched.") |> load()}
  end

  def handle_event("reject_moot", %{"id" => id}, socket) do
    reason =
      case socket.assigns.moot[id] do
        %DateTime{} = at ->
          "moot: the triggering alert resolved at #{Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")}"

        _ ->
          "moot: the triggering alert resolved"
      end

    result = Approvals.reject(id, reason, socket.assigns.current_user)
    {:noreply, socket |> report(result, "Rejected as moot.") |> load()}
  end

  def handle_event("gate", %{"id" => id, "decision" => decision}, socket) when decision in ["approved", "denied"] do
    result = CodingAgent.resolve_gate(id, decision, nil, actor_email(socket))
    {:noreply, socket |> report_addon(result, "Gate #{decision}.") |> load()}
  end

  def handle_event("merge", %{"project" => project, "number" => number}, socket) do
    result = CodingAgent.merge_held_pr(project, number, actor_email(socket))

    {:noreply, socket |> report_addon(result, "Merge requested for #{project}##{number}.") |> load()}
  end

  defp load(socket) do
    user = socket.assigns.current_user
    pending = Approvals.pending(user)

    socket
    |> assign(:pending, pending)
    |> assign(:moot, Approvals.moot(pending))
    |> assign(:approved, Approvals.approved_undispatched(user))
    |> load_addon()
  end

  defp load_addon(socket) do
    if CodingAgent.configured?() do
      with {:ok, cards} <- CodingAgent.gate_cards(nil),
           {:ok, held} <- CodingAgent.held_prs() do
        assign(socket, addon: :up, gate_cards: cards, held_prs: held)
      else
        _ -> assign(socket, addon: :down, gate_cards: [], held_prs: [])
      end
    else
      assign(socket, addon: :off, gate_cards: [], held_prs: [])
    end
  end

  defp report(socket, {:ok, _}, text), do: put_flash(socket, :info, text)

  defp report(socket, {:error, error}, _text), do: put_flash(socket, :error, OpsCenterWeb.ErrorMessage.message(error))

  defp report_addon(socket, :ok, text), do: put_flash(socket, :info, text)

  defp report_addon(socket, {:error, {:upstream, 404}}, _),
    do: put_flash(socket, :error, "That card is gone: already decided, or it timed out.")

  defp report_addon(socket, {:error, _}, _),
    do: put_flash(socket, :error, "The Agents add-on did not accept the decision. Try again.")

  defp done_text("approve"), do: "Approved."
  defp done_text("reject"), do: "Rejected."
  defp done_text("approve_dispatch"), do: "Approved and dispatched."
  defp done_text(_), do: "Done."

  defp actor_email(socket), do: to_string(socket.assigns.current_user.email)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="p-6 max-w-6xl mx-auto space-y-8">
      <div>
        <h1 class="text-2xl font-bold">{OpsCenterWeb.Nav.title(:approvals)}</h1>
        <p class="text-sm opacity-70">
          Actions that wait for a human: agent proposals and, with the Agents add-on, its gates and held pull requests.
        </p>
      </div>

      <div :if={@addon == :down} id="addon-down" class="alert alert-warning">
        <.icon name="hero-exclamation-triangle" class="size-5" />
        The Agents add-on is unreachable, so its gates and held pull requests are not shown. Proposals below are unaffected.
      </div>

      <section id="pending">
        <h2 class="text-lg font-semibold mb-3">
          Waiting <span class="badge badge-sm badge-warning ml-1">{length(@pending)}</span>
        </h2>
        <p :if={@pending == []} class="text-sm opacity-60">Nothing waiting for approval.</p>

        <div class="space-y-3">
          <div
            :for={p <- @pending}
            id={"proposal-#{p.id}"}
            class="card bg-base-200 border border-base-300 p-4 space-y-2"
          >
            <div class="flex flex-wrap items-center gap-2">
              <code class="font-semibold">{p.tool_name}</code>
              <span :if={p.risk_level} class="badge badge-sm badge-outline">{p.risk_level}</span>
              <span :if={p.scope_key} class="text-xs opacity-60">{p.scope_key}</span>
              <span :if={Map.has_key?(@moot, p.id)} class="badge badge-sm badge-info">
                alert resolved {format_ts(@moot[p.id])}
              </span>
              <span class="text-xs opacity-50 ml-auto">
                {p.created_by_email} · {format_ts(p.inserted_at)}
              </span>
            </div>
            <p class="text-sm">{p.proposed_action}</p>
            <p :if={p.diagnosis} class="text-xs opacity-70 whitespace-pre-line">{p.diagnosis}</p>
            <pre
              :if={p.tool_args not in [nil, %{}]}
              class="text-xs bg-base-300 rounded p-2 overflow-x-auto"
            >{Jason.encode!(p.tool_args, pretty: true)}</pre>

            <button
              :if={Map.has_key?(@moot, p.id)}
              type="button"
              phx-click="reject_moot"
              phx-value-id={p.id}
              class="btn btn-sm btn-outline"
            >
              Reject as moot
            </button>

            <form phx-submit="decide" class="flex flex-wrap items-center gap-2">
              <input type="hidden" name="proposal_id" value={p.id} />
              <input
                type="text"
                name="reason"
                placeholder="Reason (required)"
                aria-label="Reason"
                class="input input-sm input-bordered flex-1 min-w-48"
                autocomplete="off"
                required
              />
              <button type="submit" name="decision" value="approve" class="btn btn-sm btn-success">
                Approve
              </button>
              <button
                type="submit"
                name="decision"
                value="approve_dispatch"
                class="btn btn-sm btn-primary"
                data-confirm={"Approve and run #{p.tool_name} now? The action starts at once and cannot be recalled."}
              >
                Approve &amp; dispatch
              </button>
              <button
                type="submit"
                name="decision"
                value="reject"
                class="btn btn-sm btn-error btn-outline"
              >
                Reject
              </button>
            </form>
            <p
              :if={match?({id, _} when id == p.id, @decide_error)}
              id={"proposal-#{p.id}-error"}
              role="alert"
              class="text-sm text-error"
            >
              {elem(@decide_error, 1)}
            </p>
          </div>
        </div>
      </section>

      <section :if={@approved != []} id="approved">
        <h2 class="text-lg font-semibold mb-3">Approved, not yet dispatched</h2>
        <div class="space-y-2">
          <div
            :for={p <- @approved}
            id={"approved-#{p.id}"}
            class="flex flex-wrap items-center gap-2 bg-base-200 rounded p-3"
          >
            <code>{p.tool_name}</code>
            <span class="text-xs opacity-60">
              approved by {p.approved_by_email}: {p.approval_reason}
            </span>
            <button
              type="button"
              phx-click="dispatch"
              phx-value-id={p.id}
              class="btn btn-sm btn-primary ml-auto"
              data-confirm={"Run #{p.tool_name} now? The action starts at once and cannot be recalled."}
            >
              Dispatch
            </button>
          </div>
        </div>
      </section>

      <section :if={@addon == :up} id="gate-cards">
        <h2 class="text-lg font-semibold mb-3">
          Agent gates <span class="badge badge-sm badge-warning ml-1">{length(@gate_cards)}</span>
        </h2>
        <p :if={@gate_cards == []} class="text-sm opacity-60">No agent run is waiting at a gate.</p>
        <div class="space-y-2">
          <div
            :for={c <- @gate_cards}
            id={"gate-#{c["approval_id"]}"}
            class="card bg-base-200 border border-base-300 p-4 space-y-2"
          >
            <div class="flex flex-wrap items-center gap-2">
              <code class="font-semibold">{c["tool"]}</code>
              <span :if={c["run"]} class="text-xs opacity-70">
                {c["run"]["project_slug"]} · {c["run"]["agent_name"]} · {c["run"]["branch"]}
              </span>
              <span class="text-xs opacity-50 ml-auto">{c["requested_at"]}</span>
            </div>
            <pre
              :if={c["preview"]}
              class="text-xs bg-base-300 rounded p-2 overflow-x-auto whitespace-pre-wrap"
            >{c["preview"]}</pre>
            <div class="flex gap-2">
              <button
                type="button"
                phx-click="gate"
                phx-value-id={c["approval_id"]}
                phx-value-decision="approved"
                class="btn btn-sm btn-success"
              >
                Approve
              </button>
              <button
                type="button"
                phx-click="gate"
                phx-value-id={c["approval_id"]}
                phx-value-decision="denied"
                class="btn btn-sm btn-error btn-outline"
              >
                Deny
              </button>
            </div>
          </div>
        </div>
      </section>

      <section :if={@addon == :up} id="held-prs">
        <h2 class="text-lg font-semibold mb-3">
          Held pull requests <span class="badge badge-sm ml-1">{length(@held_prs)}</span>
        </h2>
        <p :if={@held_prs == []} class="text-sm opacity-60">
          No pull request is held for a human merge.
        </p>
        <div class="space-y-2">
          <div
            :for={h <- @held_prs}
            id={"held-#{h["project"]}-#{h["number"]}"}
            class="flex flex-wrap items-center gap-2 bg-base-200 rounded p-3"
          >
            <span class="font-mono text-sm">{h["project"]}#{h["number"]}</span>
            <span class="text-sm">{h["title"]}</span>
            <span :if={h["reason"]} class="text-xs opacity-60">held: {h["reason"]}</span>
            <button
              type="button"
              phx-click="merge"
              phx-value-project={h["project"]}
              phx-value-number={h["number"]}
              class="btn btn-sm btn-primary ml-auto"
              data-confirm={"Merge #{h["project"]}##{h["number"]}? A merge cannot be undone from here."}
            >
              Merge
            </button>
          </div>
        </div>
      </section>
    </div>
    """
  end

  defp format_ts(nil), do: ""
  defp format_ts(%DateTime{} = ts), do: Calendar.strftime(ts, "%Y-%m-%d %H:%M UTC")
  defp format_ts(other), do: to_string(other)
end

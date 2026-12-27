defmodule OpsCenterWeb.DispatchAuditLive do
  @moduledoc """
  Dispatch-audit view (B-544 / OC-C, consolidation §5).

  Read-only, admin-gated ledger of every action dispatched through the
  `dispatch_approved_action` MCP primitive (and the legacy in-app executor):
  what was dispatched, by which approval, by whom, and with what outcome. Reads
  the reused approval / idempotency / executed_by fields on AgentActionProposal
  via its `:dispatches` read action.

  B-5404 step 2: also every operator action (`OperatorAction`: Drift
  dispatches, cron and process overrides, renames), so a dispatch from /drift
  is found here as its dialog promises. `?filter=failed` shows only what
  failed, the target of Mission Control's "Refused or failed" count.
  """
  use OpsCenterWeb, :live_view

  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.OperatorAction

  require Ash.Query

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, OpsCenterWeb.Nav.title(:audit))
     |> assign(:active_tab, :dispatch_audit)
     |> assign(:filter, "all")
     |> load_dispatches()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filter = if params["filter"] == "failed", do: "failed", else: "all"
    {:noreply, socket |> assign(:filter, filter) |> load_dispatches()}
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, load_dispatches(socket)}
  end

  defp load_dispatches(socket) do
    dispatches =
      case AgentActionProposal.dispatches(actor: socket.assigns.current_user) do
        {:ok, list} -> list
        _ -> []
      end

    actions =
      OperatorAction
      |> Ash.Query.sort(executed_at: :desc)
      |> Ash.Query.limit(200)
      |> Ash.Query.load([:project, :server])
      |> Ash.read(actor: socket.assigns.current_user)
      |> case do
        {:ok, list} -> list
        _ -> []
      end

    {dispatches, actions} =
      case socket.assigns[:filter] do
        "failed" ->
          {Enum.filter(dispatches, &(&1.status == :failed)), Enum.filter(actions, &(&1.outcome == :error))}

        _ ->
          {dispatches, actions}
      end

    assign(socket, dispatches: dispatches, operator_actions: actions)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="p-6 max-w-6xl mx-auto">
      <div class="flex items-center justify-between mb-6">
        <div>
          <h1 class="text-2xl font-bold">{OpsCenterWeb.Nav.title(:audit)}</h1>
          <p class="text-sm opacity-70">
            Every approved action that was carried out: what it was, which approval allowed it, who started it and how it ended.
          </p>
        </div>
        <button id="refresh-dispatches" phx-click="refresh" class="btn btn-sm btn-outline">
          <.icon name="hero-arrow-path" class="size-4" /> Refresh
        </button>
      </div>

      <div class="mb-4 flex items-center gap-3 text-sm" id="audit-filters">
        <span class="text-base-content/60">Show:</span>
        <.link patch={~p"/audit"} class={["link", @filter == "all" && "link-primary font-bold"]}>
          Everything
        </.link>
        <.link
          patch={~p"/audit?filter=failed"}
          class={["link", @filter == "failed" && "link-primary font-bold"]}
        >
          Failed only
        </.link>
      </div>

      <h2 class="text-lg font-bold mb-2">Operator actions</h2>
      <p class="text-sm opacity-70 mb-3">
        Actions a person started directly: Drift dispatches, cron and process changes, renames.
      </p>
      <.empty_state
        :if={@operator_actions == []}
        message={
          if @filter == "failed", do: "No operator action failed.", else: "No operator action yet."
        }
      />
      <div :if={@operator_actions != []} class="overflow-x-auto mb-8">
        <table id="operator-actions-table" class="table table-zebra table-sm">
          <thead>
            <tr>
              <th>When</th>
              <th>Who</th>
              <th>Action</th>
              <th>Target</th>
              <th>Reason</th>
              <th>Result</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={a <- @operator_actions} id={"operator-action-#{a.id}"}>
              <td class="whitespace-nowrap"><.time at={a.executed_at} format={:relative} /></td>
              <td class="text-xs">{a.actor_email || "—"}</td>
              <td>{action_label(a.action_type)}</td>
              <td class="text-xs font-mono">
                {a.project && a.project.slug}{if a.server, do: " on #{a.server.name}"}
                <span :if={a.target_version} class="opacity-60">({String.slice(
                  a.target_version,
                  0,
                  12
                )})</span>
              </td>
              <td class="text-xs max-w-xs">{a.reason || "—"}</td>
              <td class="text-xs">
                <.status_badge status={outcome_status(a.outcome)} label={outcome_label(a.outcome)} />
                <span
                  :if={a.outcome_reason}
                  class="block opacity-70 max-w-xs truncate"
                  title={a.outcome_reason}
                >
                  {a.outcome_reason}
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <h2 class="text-lg font-bold mb-2">Approved actions</h2>
      <.empty_state
        :if={@dispatches == []}
        message={
          if @filter == "failed",
            do: "No approved action failed.",
            else: "No approved action has been carried out yet."
        }
      />

      <div :if={@dispatches != []} class="overflow-x-auto">
        <table id="dispatch-audit-table" class="table table-zebra table-sm">
          <thead>
            <tr>
              <th>Dispatched</th>
              <th>Action</th>
              <th>Result</th>
              <th>Approved by</th>
              <th>Dispatched by</th>
              <th>Outcome</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={d <- @dispatches} id={"dispatch-#{d.id}"}>
              <td class="whitespace-nowrap"><.time at={d.executed_at} format={:relative} /></td>
              <td><code>{d.tool_name}</code></td>
              <td>
                <span class={["badge badge-sm", status_class(d.status)]}>{d.status}</span>
              </td>
              <td class="text-xs">
                {d.approved_by_email || "—"}
                <div :if={d.approval_reason} class="opacity-60">{d.approval_reason}</div>
              </td>
              <td class="text-xs">{d.executed_by_email || "—"}</td>
              <td class="text-xs max-w-md truncate" title={d.outcome}>{d.outcome || "—"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  defp status_class(:executed), do: "badge-success"
  defp status_class(:failed), do: "badge-error"
  defp status_class(_), do: "badge-ghost"

  # start_vm -> "Start VM", project_renamed -> "Project renamed".
  defp action_label(type) do
    type
    |> to_string()
    |> String.replace("_", " ")
    |> String.capitalize()
    |> String.replace(~r/\bvm\b/, "VM")
  end

  defp outcome_status(:ok), do: :ok
  defp outcome_status(:error), do: :error
  defp outcome_status(_), do: :pending

  defp outcome_label(:ok), do: "done"
  defp outcome_label(:error), do: "failed"
  defp outcome_label(:pending), do: "started, no result"
  defp outcome_label(other), do: to_string(other)
end

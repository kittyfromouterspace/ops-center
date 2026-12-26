defmodule OpsCenterWeb.DispatchAuditLive do
  @moduledoc """
  Dispatch-audit view (B-544 / OC-C, consolidation §5).

  Read-only, admin-gated ledger of every action dispatched through the
  `dispatch_approved_action` MCP primitive (and the legacy in-app executor):
  what was dispatched, by which approval, by whom, and with what outcome. Reads
  the reused approval / idempotency / executed_by fields on AgentActionProposal
  via its `:dispatches` read action.
  """
  use OpsCenterWeb, :live_view

  alias OpsCenter.Domain.AgentActionProposal

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, OpsCenterWeb.Nav.title(:dispatch_audit))
     |> assign(:active_tab, :dispatch_audit)
     |> load_dispatches()}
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

    assign(socket, :dispatches, dispatches)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="p-6 max-w-6xl mx-auto">
      <div class="flex items-center justify-between mb-6">
        <div>
          <h1 class="text-2xl font-bold">{OpsCenterWeb.Nav.title(:dispatch_audit)}</h1>
          <p class="text-sm opacity-70">
            Every approved action that was carried out: what it was, which approval allowed it, who started it and how it ended.
          </p>
        </div>
        <button id="refresh-dispatches" phx-click="refresh" class="btn btn-sm btn-outline">
          <.icon name="hero-arrow-path" class="size-4" /> Refresh
        </button>
      </div>

      <div :if={@dispatches == []} class="alert alert-info">
        No actions have been dispatched yet.
      </div>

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
              <td class="whitespace-nowrap">{format_ts(d.executed_at)}</td>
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

  defp format_ts(nil), do: "—"
  defp format_ts(%DateTime{} = ts), do: Calendar.strftime(ts, "%Y-%m-%d %H:%M:%S UTC")
end

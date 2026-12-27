defmodule OpsCenterWeb.IncidentsLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Incident

  require Ash.Query

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        {:ok,
         socket
         |> assign(page_title: OpsCenterWeb.Nav.title(:incidents))
         |> assign(:filter, "all")
         |> load_incidents()}
    end
  end

  # B-5404: Mission Control's "Unreviewed incidents" links here with
  # ?filter=unreviewed; the other filters can be linked by their own value.
  @impl true
  def handle_params(params, _uri, socket) do
    if Map.has_key?(socket.assigns, :incidents) do
      filter =
        case params["filter"] do
          "unreviewed" -> "draft"
          f when f in ["draft", "published", "discarded"] -> f
          _ -> socket.assigns.filter
        end

      {:noreply, socket |> assign(:filter, filter) |> load_incidents()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("filter", %{"filter" => filter}, socket) do
    {:noreply, socket |> assign(:filter, filter) |> load_incidents()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:incidents)}
      subtitle="Reviews of past incidents, drafted automatically for you to complete."
    />

    <div class="flex gap-2 mb-4">
      <button
        :for={
          {label, val} <- [
            {"All", "all"},
            {"Unreviewed", "draft"},
            {"Published", "published"},
            {"Discarded", "discarded"}
          ]
        }
        class={["btn btn-sm", @filter == val && "btn-active", @filter != val && "btn-outline"]}
        phx-click="filter"
        phx-value-filter={val}
      >
        {label}
      </button>
    </div>

    <div :if={@incidents != []} class="overflow-x-auto">
      <table class="table table-sm">
        <thead>
          <tr class="text-xs uppercase tracking-wider text-base-content/50">
            <th>Status</th>
            <th>Rule</th>
            <th>Scope</th>
            <th>Severity</th>
            <th>Opened</th>
            <th>MTTR</th>
            <th></th>
          </tr>
        </thead>
        <tbody>
          <tr :for={inc <- @incidents} class="hover">
            <td>
              <span class={[
                "badge badge-xs font-mono",
                inc.status == :draft && "badge-warning",
                inc.status == :published && "badge-success",
                inc.status == :discarded && "badge-ghost"
              ]}>
                {inc.status}
              </span>
            </td>
            <td class="font-mono text-xs">{short_module(inc.rule_module)}</td>
            <td class="text-xs">{inc.scope_key || "—"}</td>
            <td>
              <span class={[
                "text-xs",
                inc.severity_peak == :critical && "text-error",
                inc.severity_peak == :warning && "text-warning"
              ]}>
                {inc.severity_peak || "—"}
              </span>
            </td>
            <td class="text-xs text-base-content/60">{format_time(inc.opened_at)}</td>
            <td class="font-mono text-xs">{format_mttr(inc.mttr_seconds)}</td>
            <td>
              <.link navigate={"/incidents/#{inc.id}"} class="btn btn-xs btn-ghost">
                Review
              </.link>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <div :if={@incidents == []} id="incidents-empty">
      <.empty_state
        message="No incidents."
        icon_name="hero-shield-check"
      >
        <:action>
          A review is drafted here by itself after an incident. There is nothing to set up.
        </:action>
      </.empty_state>
    </div>
    """
  end

  defp load_incidents(socket) do
    actor = socket.assigns.current_user
    filter = socket.assigns.filter

    incidents =
      if filter == "draft" do
        safe(SafeRead.read(Incident, action: :unreviewed, actor: actor))
      else
        Incident
        |> Ash.Query.sort(opened_at: :desc)
        |> Ash.Query.limit(50)
        |> then(fn query ->
          if filter in ["published", "discarded"] do
            Ash.Query.filter(query, status == ^String.to_existing_atom(filter))
          else
            query
          end
        end)
        |> then(&safe(SafeRead.read(&1, actor: actor)))
      end

    assign(socket, :incidents, incidents)
  end

  defp safe({:ok, rows}), do: rows
  defp safe(_), do: []

  defp short_module(nil), do: "—"
  defp short_module(mod), do: mod |> String.split(".") |> List.last() || mod

  defp format_time(nil), do: "—"
  defp format_time(dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")

  defp format_mttr(nil), do: "—"
  defp format_mttr(sec) when sec < 60, do: "#{sec}s"
  defp format_mttr(sec), do: "#{div(sec, 60)}m #{rem(sec, 60)}s"
end

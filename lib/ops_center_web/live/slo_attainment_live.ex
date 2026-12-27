defmodule OpsCenterWeb.SloAttainmentLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Monitoring.SliWindow

  @sli_labels %{
    public_availability: {"A", "Public availability", "HTTPS probes 2xx / total probes"},
    health_check: {"B", "Replica health", "Minutes with passing health / total minutes"},
    reconciler: {"D", "Reconciler liveness", "Ticks with >=1 decision / expected ticks"},
    database_replication: {"E", "DB write availability", "Seconds with leader + low lag / total"},
    resource_metrics: {"F", "Disk / backup RPO", "Disk < 95% + backups within RPO"}
  }

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        {:ok,
         assign(socket,
           page_title: OpsCenterWeb.Nav.title(:slo_attainment),
           sli_data: compute_sli_data()
         )}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    {:noreply, assign(socket, sli_data: compute_sli_data())}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:slo_attainment)}
      subtitle="How well each service met its targets over the last 30 days."
    >
      <:actions>
        <button class="btn btn-sm btn-outline" phx-click="refresh">Refresh</button>
      </:actions>
    </.page_header>

    <div class="grid grid-cols-1 lg:grid-cols-2 gap-4">
      <div :for={{sli, data} <- @sli_data} class="cyber-card p-5">
        <div class="flex items-center justify-between mb-3">
          <div>
            <span class="badge badge-sm font-mono mr-2">{data.id}</span>
            <span class="font-bold text-sm tracking-wider text-primary/90">{data.label}</span>
          </div>
          <.attainment_badge attainment={data.attainment} target={data.target} />
        </div>
        <p class="text-xs text-base-content/40 mb-4">{data.description}</p>

        <div class="grid grid-cols-3 gap-4 mb-3">
          <div>
            <div class="text-xs text-base-content/40 uppercase">Attainment</div>
            <div class={["font-mono text-lg", attainment_color(data.attainment, data.target)]}>
              {format_pct(data.attainment)}
            </div>
          </div>
          <div>
            <div class="text-xs text-base-content/40 uppercase">SLO target</div>
            <div class="font-mono text-lg text-base-content/70">
              {format_pct(data.target)}
            </div>
          </div>
          <div>
            <div class="text-xs text-base-content/40 uppercase">Budget left</div>
            <div class={["font-mono text-lg", budget_color(data.attainment, data.target)]}>
              {budget_remaining(data.attainment, data.target)}
            </div>
          </div>
        </div>

        <div class="w-full bg-base-300 rounded-full h-2 mt-2">
          <div
            class={[
              "h-2 rounded-full transition-all duration-500",
              attainment_bar_color(data.attainment, data.target)
            ]}
            style={"width: #{min(bar_width(data.attainment), 100)}%"}
          >
          </div>
        </div>

        <div :if={data.scopes != []} class="mt-4 pt-3 border-t border-base-content/10">
          <div class="text-xs text-base-content/40 uppercase mb-2">Per-scope breakdown</div>
          <div class="space-y-1">
            <div :for={{scope, att} <- data.scopes} class="flex items-center justify-between text-xs">
              <span class="font-mono text-base-content/60">{format_scope(scope)}</span>
              <span class={["font-mono", attainment_color(att, data.target)]}>
                {format_pct(att)}
              </span>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp compute_sli_data do
    Enum.map(SliWindow.slis(), fn sli ->
      {id, label, description} = Map.get(@sli_labels, sli, {"?", to_string(sli), ""})
      target = SliWindow.slo_target(sli)
      scopes = SliWindow.all_scopes(sli)

      {total_good, total_events} =
        Enum.reduce(scopes, {0, 0}, fn {_scope, g, t}, {ga, ta} -> {ga + g, ta + t} end)

      attainment = if total_events > 0, do: total_good / total_events

      scope_attainments =
        scopes
        |> Enum.map(fn {scope, good, total} ->
          att = if total > 0, do: good / total
          {scope, att}
        end)
        |> Enum.filter(fn {_, att} -> att != nil end)

      {sli,
       %{
         id: id,
         label: label,
         description: description,
         target: target,
         attainment: attainment,
         scopes: scope_attainments
       }}
    end)
  end

  defp attainment_badge(assigns) do
    ~H"""
    <span class={[
      "badge badge-sm font-mono",
      meets_slo?(@attainment, @target) && "badge-success",
      !meets_slo?(@attainment, @target) && @attainment != nil && "badge-error",
      @attainment == nil && "badge-ghost"
    ]}>
      <%= cond do %>
        <% @attainment == nil -> %>
          no data
        <% meets_slo?(@attainment, @target) -> %>
          SLO met
        <% true -> %>
          SLO breached
      <% end %>
    </span>
    """
  end

  defp meets_slo?(nil, _), do: false

  defp meets_slo?(attainment, target) when is_float(attainment) and is_float(target), do: attainment >= target

  defp attainment_color(nil, _), do: "text-base-content/30"
  defp attainment_color(att, target) when att >= target, do: "text-success"
  defp attainment_color(_, _), do: "text-error"

  defp budget_color(nil, _), do: "text-base-content/30"
  defp budget_color(att, target) when att >= target, do: "text-success"
  defp budget_color(att, target) when att >= target * 0.8, do: "text-warning"
  defp budget_color(_, _), do: "text-error"

  defp attainment_bar_color(nil, _), do: "bg-base-content/20"
  defp attainment_bar_color(att, target) when att >= target, do: "bg-success"
  defp attainment_bar_color(_, _), do: "bg-error"

  defp budget_remaining(nil, _), do: "—"

  defp budget_remaining(att, target) when is_float(att) and is_float(target) do
    if att >= target do
      budget_pct = (att - target) / (1 - target) * 100
      "#{Float.round(budget_pct, 1)}% left"
    else
      "exhausted"
    end
  end

  defp bar_width(nil), do: 0
  defp bar_width(att) when is_float(att), do: Float.round(att * 100, 1)

  defp format_pct(nil), do: "—"
  defp format_pct(val) when is_float(val), do: "#{Float.round(val * 100, 2)}%"

  defp format_scope(scope) when is_binary(scope), do: scope
  defp format_scope(:platform), do: "platform"
  defp format_scope(other), do: inspect(other)
end

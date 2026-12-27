defmodule OpsCenterWeb.LogsLive do
  @moduledoc """
  Logs, with two tabs (B-5397): Logs (this module, the VictoriaLogs search)
  and Findings (`LogsLive.FindingsTab`, was the `/log-analysis` list; fleet
  operators only). The tab is `?tab=`.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers,
    only: [has_infrastructure_access?: 1, filter_projects: 2]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.VictoriaLogs.Client
  alias OpsCenterWeb.LogsLive.FindingsTab

  @default_limit 200
  @refresh_interval 5_000
  @histogram_buckets 30

  @impl true
  def mount(_params, _session, socket) do
    healthy = Client.healthy?()

    projects =
      case SafeRead.read(OpsCenter.Domain.Project,
             actor: socket.assigns.current_user,
             page: false
           ) do
        {:ok, ps} ->
          ps
          |> filter_projects(socket)
          |> Enum.sort_by(& &1.slug)

        _ ->
          []
      end

    services = Enum.map(projects, & &1.slug)
    infra_access = has_infrastructure_access?(socket.assigns.current_user)

    # Build host list from registered servers
    hosts =
      case SafeRead.read(OpsCenter.Domain.Server, actor: socket.assigns.current_user, page: false) do
        {:ok, hs} ->
          hs
          |> Enum.map(& &1.name)
          |> Enum.sort()

        _ ->
          []
      end

    {:ok,
     socket
     |> assign(
       page_title: OpsCenterWeb.Nav.title(:logs),
       logs: [],
       loading: healthy,
       healthy: healthy,
       live_tail: false,
       filters: default_filters(),
       error: if(!healthy, do: "VictoriaLogs unreachable at #{Client.base_url()}"),
       remote_errors: [],
       selected_log: nil,
       histogram: %{},
       services: services,
       hosts: hosts,
       infra_access: infra_access,
       tabs: if(infra_access, do: [logs: "Logs", findings: "Findings"], else: [logs: "Logs"]),
       tab: :logs
     )
     |> then(fn s -> if healthy, do: load_logs_async(s), else: s end)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = tab_param(params, socket.assigns.tabs)

    if tab == :findings and connected?(socket) and !socket.assigns[:findings_subscribed] do
      OpsCenter.PubSub.Broadcaster.subscribe(:alerts)
    end

    socket =
      if tab == :findings,
        do: socket |> assign(:findings_subscribed, true) |> FindingsTab.load(),
        else: socket

    {:noreply, assign(socket, :tab, tab)}
  end

  @impl true
  def handle_event(event, params, socket) when event in ["filter_severity", "filter_rule"],
    do: {:noreply, FindingsTab.handle_event(event, params, socket)}

  def handle_event("filter", params, socket) do
    filters = %{
      level: params["level"] || "all",
      service: params["service"] || "all",
      host: params["host"] || "all",
      search: params["search"] || "",
      time_range: params["time_range"] || "1h"
    }

    {:noreply,
     socket
     |> assign(filters: filters, loading: true, selected_log: nil)
     |> load_logs_async()}
  end

  def handle_event("toggle_tail", _params, socket) do
    new_tail = !socket.assigns.live_tail

    if new_tail do
      Process.send_after(self(), :tail_refresh, @refresh_interval)
    end

    {:noreply, assign(socket, :live_tail, new_tail)}
  end

  def handle_event("select_log", %{"idx" => idx_str}, socket) do
    idx = String.to_integer(idx_str)
    log = Enum.at(socket.assigns.logs, idx)

    selected =
      if socket.assigns.selected_log == log, do: nil, else: log

    {:noreply, assign(socket, :selected_log, selected)}
  end

  def handle_event("close_detail", _params, socket) do
    {:noreply, assign(socket, :selected_log, nil)}
  end

  @impl true
  def handle_info({ref, {:logs_result, result}}, socket) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, logs, remote_errors} ->
        {:noreply,
         assign(socket,
           logs: logs,
           loading: false,
           healthy: true,
           error: nil,
           remote_errors: remote_errors
         )}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           loading: false,
           healthy: false,
           error: OpsCenterWeb.ErrorMessage.message(reason)
         )}
    end
  end

  def handle_info({ref, {:histogram_result, result}}, socket) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, hits} -> {:noreply, assign(socket, :histogram, hits)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info(:tail_refresh, socket) do
    if socket.assigns.live_tail do
      Process.send_after(self(), :tail_refresh, @refresh_interval)
      {:noreply, load_logs_async(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:alerts, _payload}, %{assigns: %{tab: :findings}} = socket), do: {:noreply, FindingsTab.load(socket)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  # ── Data Loading ────────────────────────────────────────────────────

  defp load_logs_async(socket) do
    filters = socket.assigns.filters
    allowed = if socket.assigns.infra_access, do: :all, else: socket.assigns.services

    Task.async(fn ->
      {:logs_result, query_logs_cluster(filters, allowed)}
    end)

    Task.async(fn ->
      {:histogram_result, query_histogram(filters, allowed)}
    end)

    socket
  end

  defp query_logs_cluster(filters, allowed) do
    query = build_query(filters, allowed)
    Client.query_cluster(query, start: filters.time_range, limit: @default_limit)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp query_histogram(filters, allowed) do
    query = build_query(filters, allowed)
    step = histogram_step(filters.time_range)
    Client.hits_cluster(query, start: filters.time_range, step: step)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp histogram_step("5m"), do: "10s"
  defp histogram_step("15m"), do: "30s"
  defp histogram_step("1h"), do: "2m"
  defp histogram_step("6h"), do: "12m"
  defp histogram_step("24h"), do: "48m"
  defp histogram_step("7d"), do: "6h"
  defp histogram_step(_), do: "5m"

  # ── Query Building ──────────────────────────────────────────────────

  defp build_query(filters, allowed_services) do
    parts = []

    parts =
      case filters.level do
        "all" -> parts
        level -> ["level:#{level}" | parts]
      end

    # Match both JSON-ingested logs (service:) and syslog-ingested logs (app_name:)
    parts =
      case {filters.service, allowed_services} do
        {"all", :all} ->
          parts

        {"all", services} when is_list(services) ->
          clause = Enum.map_join(services, " OR ", &"(service:#{&1} OR app_name:#{&1})")

          ["(#{clause})" | parts]

        {service, _} ->
          ["(service:#{service} OR app_name:#{service})" | parts]
      end

    parts =
      case filters.host do
        "all" -> parts
        host -> ["(host:#{host} OR hostname:#{host})" | parts]
      end

    parts =
      case filters.search do
        "" -> parts
        search -> [search | parts]
      end

    case parts do
      [] -> "*"
      _ -> Enum.join(parts, " AND ")
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp default_filters do
    %{
      level: "all",
      service: "all",
      host: "all",
      search: "",
      time_range: "1h"
    }
  end

  defp level_badge_class(level) do
    case level do
      "error" -> "badge badge-error badge-sm"
      "warning" -> "badge badge-warning badge-sm"
      "info" -> "badge badge-info badge-sm"
      "debug" -> "badge badge-ghost badge-sm"
      _ -> "badge badge-sm"
    end
  end

  defp format_time(time_string) when is_binary(time_string) do
    case DateTime.from_iso8601(time_string) do
      {:ok, dt, _} -> Calendar.strftime(dt, "%H:%M:%S.%f")
      _ -> time_string
    end
  end

  defp format_time(_), do: ""

  defp format_date(time_string) when is_binary(time_string) do
    case DateTime.from_iso8601(time_string) do
      {:ok, dt, _} -> Calendar.strftime(dt, "%Y-%m-%d")
      _ -> ""
    end
  end

  defp format_date(_), do: ""

  @known_fields ~w(_msg _time _stream _stream_id level service host module pid request_id)

  defp metadata_fields(log) when is_map(log) do
    log
    |> Map.drop(@known_fields)
    |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp metadata_fields(_), do: []

  defp histogram_bars(histogram) when map_size(histogram) == 0, do: []

  defp histogram_bars(histogram) do
    sorted =
      histogram
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.take(-@histogram_buckets)

    max_val = sorted |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> 1 end) |> max(1)

    Enum.map(sorted, fn {timestamp, count} ->
      pct = round(count / max_val * 100)
      %{timestamp: timestamp, count: count, pct: max(pct, 1)}
    end)
  end

  defp format_bar_time(timestamp) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, dt, _} -> Calendar.strftime(dt, "%H:%M")
      _ -> timestamp
    end
  end

  defp format_bar_time(_), do: ""

  # ── Render ──────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title={OpsCenterWeb.Nav.title(:logs)} subtitle="Logs from every mission and server.">
      <:actions>
        <div
          :for={{node_name, reason} <- @remote_errors}
          class="badge badge-warning badge-sm tracking-wider"
          title={OpsCenterWeb.ErrorMessage.message(reason)}
        >
          {node_name} unreachable
        </div>
        <div class={[
          "badge badge-sm tracking-wider",
          if(@healthy, do: "badge-success", else: "badge-error")
        ]}>
          {if @healthy, do: "VICTORIALOGS LINKED", else: "VICTORIALOGS OFFLINE"}
        </div>
        <.action_button
          icon_name="hero-arrow-path"
          label={if @live_tail, do: "LIVE // ON", else: "LIVE // OFF"}
          variant={if @live_tail, do: "primary", else: "ghost"}
          event="toggle_tail"
        />
      </:actions>
    </.page_header>

    <.page_tabs :if={length(@tabs) > 1} path="/logs" tabs={@tabs} active={@tab} />

    <FindingsTab.tab
      :if={@tab == :findings}
      findings={@findings}
      stats={@finding_stats}
      rules={@finding_rules}
      filter_severity={@filter_severity}
      filter_rule={@filter_rule}
    />

    <div :if={@tab == :logs}>
      <%!-- Filters --%>
      <form id="signal-intel-filter-form" phx-change="filter" class="cyber-card p-4 mb-4">
        <div class="flex flex-wrap gap-3 items-end">
          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Level</span>
            </label>
            <select name="level" class="select select-bordered select-sm">
              <option value="all" selected={@filters.level == "all"}>ALL LEVELS</option>
              <option value="error" selected={@filters.level == "error"}>ERROR</option>
              <option value="warning" selected={@filters.level == "warning"}>WARNING</option>
              <option value="info" selected={@filters.level == "info"}>INFO</option>
              <option value="debug" selected={@filters.level == "debug"}>DEBUG</option>
            </select>
          </div>

          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Service</span>
            </label>
            <select name="service" class="select select-bordered select-sm">
              <option value="all" selected={@filters.service == "all"}>ALL SERVICES</option>
              <option :for={slug <- @services} value={slug} selected={@filters.service == slug}>
                {slug}
              </option>
            </select>
          </div>

          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Host</span>
            </label>
            <select name="host" class="select select-bordered select-sm">
              <option value="all" selected={@filters.host == "all"}>ALL HOSTS</option>
              <option :for={host <- @hosts} value={host} selected={@filters.host == host}>
                {host}
              </option>
            </select>
          </div>

          <div class="form-control">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Time Range</span>
            </label>
            <select name="time_range" class="select select-bordered select-sm">
              <option value="5m" selected={@filters.time_range == "5m"}>5 MIN</option>
              <option value="15m" selected={@filters.time_range == "15m"}>15 MIN</option>
              <option value="1h" selected={@filters.time_range == "1h"}>1 HOUR</option>
              <option value="6h" selected={@filters.time_range == "6h"}>6 HOURS</option>
              <option value="24h" selected={@filters.time_range == "24h"}>24 HOURS</option>
              <option value="7d" selected={@filters.time_range == "7d"}>7 DAYS</option>
            </select>
          </div>

          <div class="form-control flex-1">
            <label class="label">
              <span class="label-text uppercase text-xs tracking-wider">Search (LogsQL)</span>
            </label>
            <input
              type="text"
              name="search"
              value={@filters.search}
              placeholder="Search signal intercepts..."
              class="input input-bordered input-sm w-full font-mono"
              phx-debounce="500"
            />
          </div>
        </div>
      </form>

      <%!-- Histogram --%>
      <.histogram bars={histogram_bars(@histogram)} />

      <%!-- Errors --%>
      <div :if={@error} class="alert alert-error mb-4 tracking-wider text-sm">
        <.icon name="hero-exclamation-triangle" class="size-5" />
        <span>SIGNAL ERROR // {@error}</span>
      </div>

      <%!-- Loading --%>
      <div :if={@loading} class="flex justify-center py-8">
        <span class="loading loading-spinner loading-lg text-primary"></span>
      </div>

      <%!-- Empty state --%>
      <div :if={!@loading and @logs == []} id="logs-empty">
        <.empty_state message="No log lines match." icon_name="hero-signal">
          <:action>
            Change the filters or the time range. A new mission's lines arrive once its first VM runs.
          </:action>
        </.empty_state>
      </div>

      <%!-- Log table + detail --%>
      <div :if={!@loading and @logs != []} class="flex gap-4">
        <div class={["overflow-x-auto", if(@selected_log, do: "flex-1", else: "w-full")]}>
          <div class="text-xs text-base-content/50 mb-1 tracking-wider">
            {length(@logs)} INTERCEPTS
            <span :if={length(Node.list()) > 0}>
              FROM {length(Node.list()) + 1} NODES
            </span>
          </div>
          <table class="table table-xs table-zebra w-full font-mono">
            <thead>
              <tr>
                <th class="w-28 uppercase text-xs tracking-wider">Time</th>
                <th class="w-16 uppercase text-xs tracking-wider">Level</th>
                <th class="w-20 uppercase text-xs tracking-wider">Service</th>
                <th class="w-20 uppercase text-xs tracking-wider">Host</th>
                <th class="uppercase text-xs tracking-wider">Message</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{log, idx} <- Enum.with_index(@logs)}
                class={[
                  "hover cursor-pointer",
                  if(@selected_log == log, do: "bg-primary/10")
                ]}
                phx-click="select_log"
                phx-value-idx={idx}
              >
                <td class="whitespace-nowrap text-xs">
                  <span class="opacity-50">{format_date(log["_time"])}</span>
                  <br />{format_time(log["_time"])}
                </td>
                <td>
                  <span class={level_badge_class(log["level"])}>{log["level"]}</span>
                </td>
                <td class="text-xs">{log["service"] || "-"}</td>
                <td class="text-xs">{log["host"] || log["hostname"] || "-"}</td>
                <td class="text-xs max-w-xl truncate" title={log["_msg"]}>
                  {log["_msg"]}
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <%!-- Detail Drawer --%>
        <.log_detail :if={@selected_log} log={@selected_log} />
      </div>
    </div>
    """
  end

  # ── Sub-components ──────────────────────────────────────────────────

  attr :bars, :list, required: true

  defp histogram(assigns) do
    ~H"""
    <div :if={@bars != []} class="cyber-card p-3 mb-4">
      <div class="text-xs tracking-wider text-primary/50 mb-2">// SIGNAL FREQUENCY</div>
      <div class="flex items-end gap-px h-16">
        <div
          :for={bar <- @bars}
          class="flex-1 bg-primary/60 hover:bg-primary rounded-t-sm transition-colors min-w-[2px]"
          style={"height: #{bar.pct}%"}
          title={"#{format_bar_time(bar.timestamp)}: #{bar.count} intercepts"}
        >
        </div>
      </div>
      <div class="flex justify-between text-xs text-base-content/40 mt-1">
        <span :if={List.first(@bars)}>{format_bar_time(List.first(@bars).timestamp)}</span>
        <span :if={List.last(@bars)}>{format_bar_time(List.last(@bars).timestamp)}</span>
      </div>
    </div>
    """
  end

  attr :log, :map, required: true

  defp log_detail(assigns) do
    ~H"""
    <div class="w-96 shrink-0 cyber-card p-4 overflow-y-auto max-h-[70vh] sticky top-4">
      <div class="flex items-center justify-between mb-3">
        <h3 class="font-bold text-sm tracking-wider uppercase text-primary/90">
          // Signal Detail
        </h3>
        <button phx-click="close_detail" class="btn btn-ghost btn-xs">
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>

      <div class="space-y-3 text-xs font-mono">
        <div>
          <div class="text-base-content/50 mb-1 tracking-wider">TIMESTAMP</div>
          <div>{@log["_time"]}</div>
        </div>

        <div>
          <div class="text-base-content/50 mb-1 tracking-wider">LEVEL</div>
          <span class={level_badge_class(@log["level"])}>{@log["level"]}</span>
        </div>

        <div>
          <div class="text-base-content/50 mb-1 tracking-wider">SERVICE / HOST</div>
          <div>
            {@log["service"] || @log["app_name"] || "-"} / {@log["host"] || @log["hostname"] || "-"}
          </div>
        </div>

        <div :if={@log["module"]}>
          <div class="text-base-content/50 mb-1 tracking-wider">MODULE</div>
          <div class="break-all">{@log["module"]}</div>
        </div>

        <div :if={@log["pid"]}>
          <div class="text-base-content/50 mb-1 tracking-wider">PID</div>
          <div>{@log["pid"]}</div>
        </div>

        <div>
          <div class="text-base-content/50 mb-1 tracking-wider">MESSAGE</div>
          <div class="whitespace-pre-wrap break-all bg-base-300 p-2 rounded max-h-48 overflow-y-auto">
            {@log["_msg"]}
          </div>
        </div>

        <div :if={@log["_stream"]}>
          <div class="text-base-content/50 mb-1 tracking-wider">STREAM</div>
          <div class="break-all">{@log["_stream"]}</div>
        </div>

        <div :if={metadata_fields(@log) != []}>
          <div class="text-base-content/50 mb-1 tracking-wider">METADATA</div>
          <div class="bg-base-300 rounded p-2 space-y-1">
            <div :for={{key, value} <- metadata_fields(@log)} class="flex gap-2">
              <span class="text-primary shrink-0">{key}:</span>
              <span class="break-all">{value}</span>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end
end

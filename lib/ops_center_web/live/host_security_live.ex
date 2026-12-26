defmodule OpsCenterWeb.HostSecurityLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Domain.Server
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenter.Security.EventHandler

  @refresh_ms 10_000

  @impl true
  def mount(_params, _session, socket) do
    # Host security events are fleet-level (every host's Falco/auth feed).
    case require_infrastructure_access(socket) do
      :ok -> {:ok, mount_operator(socket)}
      {:error, socket} -> {:ok, socket}
    end
  end

  defp mount_operator(socket) do
    {:ok, servers} = Server.list(actor: socket.assigns.current_user)

    Broadcaster.subscribe(:security)

    socket =
      assign(socket,
        page_title: OpsCenterWeb.Nav.title(:host_security),
        active_tab: :security,
        servers: servers,
        selected_host: nil,
        events: [],
        filter_severity: "all",
        filter_source: "all",
        host_event_counts: %{},
        last_falco_event_at: nil
      )

    socket = load_events(socket)

    if connected?(socket), do: Process.send_after(self(), :refresh, @refresh_ms)

    socket
  end

  @impl true
  def handle_params(params, _url, socket) do
    host = params["host"]

    socket =
      if host do
        assign(socket, selected_host: host)
      else
        assign(socket, selected_host: nil)
      end

    {:noreply, socket}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, load_events(socket)}
  end

  @impl true
  def handle_info({:security, _payload}, socket) do
    {:noreply, load_events(socket)}
  end

  @impl true
  def handle_event("select_host", %{"host" => host}, socket) do
    {:noreply, push_patch(socket, to: "/host-security/#{host}")}
  end

  def handle_event("filter_severity", %{"severity" => severity}, socket) do
    {:noreply, assign(socket, filter_severity: severity)}
  end

  def handle_event("filter_source", %{"source" => source}, socket) do
    {:noreply, assign(socket, filter_source: source)}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply, assign(socket, filter_severity: "all", filter_source: "all")}
  end

  defp load_events(socket) do
    all_events = EventHandler.list_events(limit: 200)
    last_falco = EventHandler.last_falco_event_at()

    host_counts =
      all_events
      |> Enum.group_by(& &1["host"])
      |> Map.new(fn {host, host_events} ->
        {host,
         %{
           total: length(host_events),
           critical: count_by(host_events, "critical"),
           warning: count_by(host_events, "warning")
         }}
      end)

    filtered =
      Enum.filter(all_events, fn e ->
        (socket.assigns.filter_severity == "all" ||
           e["severity"] == socket.assigns.filter_severity) &&
          (socket.assigns.filter_source == "all" || e["source"] == socket.assigns.filter_source)
      end)

    selected_events =
      if socket.assigns.selected_host do
        Enum.filter(filtered, &(&1["host"] == socket.assigns.selected_host))
      else
        filtered
      end

    assign(socket,
      events: selected_events,
      host_event_counts: host_counts,
      last_falco_event_at: last_falco
    )
  end

  defp count_by(events, severity) do
    Enum.count(events, &(&1["severity"] == severity))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:host_security)}
      subtitle="Intrusion detection and periodic scans on each server."
    />

    <div class="grid grid-cols-1 lg:grid-cols-4 gap-4 mb-6">
      <.host_posture_card
        :for={server <- @servers}
        server={server}
        stats={Map.get(@host_event_counts, server.name, %{total: 0, critical: 0, warning: 0})}
        last_falco_event_at={@last_falco_event_at}
      />
    </div>

    <div :if={@selected_host} class="space-y-4">
      <div class="flex items-center justify-between">
        <h2 class="text-sm font-bold tracking-wider text-primary">
          // {@selected_host} — SECURITY EVENTS ({length(@events)})
        </h2>
        <div class="flex gap-2">
          <.filter_btn current={@filter_source} value="all" label="ALL" event="filter_source" />
          <.filter_btn current={@filter_source} value="falco" label="FALCO" event="filter_source" />
          <.filter_btn
            current={@filter_source}
            value="process_scan"
            label="SCAN"
            event="filter_source"
          />
          <.filter_btn current={@filter_severity} value="all" label="ALL" event="filter_severity" />
          <.filter_btn
            current={@filter_severity}
            value="critical"
            label="CRIT"
            event="filter_severity"
          />
          <.filter_btn
            current={@filter_severity}
            value="warning"
            label="WARN"
            event="filter_severity"
          />
          <.filter_btn current={@filter_severity} value="info" label="INFO" event="filter_severity" />
          <button
            :if={@filter_severity != "all" or @filter_source != "all"}
            phx-click="clear_filters"
            class="btn btn-ghost btn-xs"
          >
            CLEAR
          </button>
        </div>
      </div>

      <div class="cyber-card p-0 overflow-hidden">
        <div :if={@events == []} class="text-xs text-base-content/40 text-center py-8">
          No matching events
        </div>
        <.event_row :for={{event, i} <- Enum.with_index(@events)} event={event} index={i} />
      </div>
    </div>

    <div :if={!@selected_host} class="space-y-4">
      <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 gap-4">
        <.security_section_card
          title="File Integrity"
          icon="hero-shield-check"
          description="FIM baseline status for critical files"
        />
        <.security_section_card
          title="Process Whitelist"
          icon="hero-list-bullet"
          description="Allowed binaries and running processes"
        />
        <.security_section_card
          title="Falco Status"
          icon="hero-signal"
          description={"eBPF daemon — #{if @last_falco_event_at, do: "last event: #{relative_time(@last_falco_event_at)}", else: "no events received"}"}
        />
      </div>
    </div>
    """
  end

  attr :server, :map, required: true
  attr :stats, :map, required: true
  attr :last_falco_event_at, :any, required: true

  defp host_posture_card(assigns) do
    %{stats: stats} = assigns

    {posture, bg_class, badge_class} =
      cond do
        stats.critical > 0 -> {"compromised", "border-red-500/30 bg-red-500/5", "badge-error"}
        stats.warning > 0 -> {"warning", "border-yellow-500/30 bg-yellow-500/5", "badge-warning"}
        true -> {"healthy", "border-emerald-500/30 bg-emerald-500/5", "badge-success"}
      end

    assigns = assign(assigns, posture: posture, bg_class: bg_class, badge_class: badge_class)

    ~H"""
    <button
      phx-click="select_host"
      phx-value-host={@server.name}
      class={[
        "cyber-card p-4 text-left cursor-pointer hover:border-primary/50 transition-colors",
        @bg_class
      ]}
    >
      <div class="flex items-center justify-between mb-2">
        <span class="text-xs font-bold tracking-wider uppercase text-primary">
          {@server.name}
        </span>
        <span class={"badge badge-sm #{@badge_class}"}>
          {@posture}
        </span>
      </div>
      <div class="flex gap-3 text-[0.6rem] text-base-content/40">
        <span>{@stats.total} events</span>
        <span :if={@stats.critical > 0} class="text-red-400">{@stats.critical} critical</span>
        <span :if={@stats.warning > 0} class="text-yellow-400">{@stats.warning} warning</span>
      </div>
    </button>
    """
  end

  attr :event, :map, required: true
  attr :index, :integer, required: true

  defp event_row(assigns) do
    ~H"""
    <div class={[
      "flex items-start gap-3 px-4 py-2.5 border-b border-base-300/10 text-xs font-mono",
      if(@index == 0, do: "pt-3"),
      if(@event["severity"] == "critical", do: "bg-red-500/5"),
      if(@event["severity"] == "warning", do: "bg-yellow-500/5")
    ]}>
      <span class={[
        "w-1.5 h-1.5 rounded-full mt-1.5 shrink-0",
        case(@event["severity"]) do
          "critical" -> "bg-red-500"
          "warning" -> "bg-yellow-500"
          _ -> "bg-blue-500"
        end
      ]}></span>
      <div class="min-w-0 flex-1">
        <div class="flex items-center gap-2 mb-0.5">
          <span class={[
            "text-[0.55rem] font-bold tracking-widest uppercase",
            case(@event["severity"]) do
              "critical" -> "text-red-400"
              "warning" -> "text-yellow-400"
              _ -> "text-blue-400"
            end
          ]}>
            {@event["severity"]}
          </span>
          <span class="text-primary/60">{@event["source"]}</span>
          <span class="text-base-content/30">/</span>
          <span class="text-base-content/70">{@event["rule"]}</span>
          <span class="text-base-content/30">/</span>
          <span class="text-base-content/40">{@event["host"]}</span>
        </div>
        <div class="text-base-content/60 truncate">
          {@event["message"]}
        </div>
        <div class="text-[0.5rem] text-base-content/30 mt-0.5">
          {format_timestamp(@event["_received_at"] || @event["timestamp"])}
        </div>
      </div>
    </div>
    """
  end

  attr :current, :string, required: true
  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :event, :string, required: true

  @filter_value_attrs %{
    "filter_source" => :"phx-value-source",
    "filter_severity" => :"phx-value-severity"
  }

  defp filter_btn(assigns) do
    value_attr = Map.fetch!(@filter_value_attrs, assigns.event)
    assigns = assign(assigns, :extra_attrs, [{value_attr, assigns.value}])

    ~H"""
    <button
      phx-click={@event}
      {@extra_attrs}
      class={["btn btn-xs", if(@current == @value, do: "btn-primary", else: "btn-ghost")]}
    >
      {@label}
    </button>
    """
  end

  attr :title, :string, required: true
  attr :icon, :string, required: true
  attr :description, :string, required: true

  defp security_section_card(assigns) do
    ~H"""
    <div class="cyber-card p-4">
      <div class="flex items-center gap-2 mb-2">
        <.icon name={@icon} class="w-4 h-4 text-primary" />
        <span class="text-xs font-bold tracking-wider uppercase text-primary">
          {@title}
        </span>
      </div>
      <p class="text-[0.6rem] text-base-content/40">
        {@description}
      </p>
    </div>
    """
  end

  defp format_timestamp(nil), do: ""

  defp format_timestamp(ts) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> format_timestamp(dt)
      _ -> ts
    end
  end

  defp format_timestamp(%DateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S UTC")
  end

  # (nil clause removed: Elixir 1.20's type system proves callers pass a parsed
  # %DateTime{} here, so the nil fallback was unreachable)
  defp relative_time(%DateTime{} = dt) do
    now = DateTime.utc_now()
    diff = DateTime.diff(now, dt, :second)

    cond do
      diff < 60 -> "#{diff}s ago"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3600)}h ago"
      true -> "#{div(diff, 86_400)}d ago"
    end
  end
end

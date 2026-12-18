defmodule OpsCenterWeb.DashboardLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.HealthCheck
  alias OpsCenter.Domain.MetricHelpers
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.Vm
  alias OpsCenter.Monitoring.Category
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query

  @refresh_interval 5_000

  @impl true
  def mount(_params, _session, socket) do
    if socket.assigns.current_user.platform_role == :mission_user do
      {:ok, Phoenix.LiveView.push_navigate(socket, to: "/missions")}
    else
      if connected?(socket) do
        Broadcaster.subscribe(:metrics)
        Broadcaster.subscribe(:health)
        Broadcaster.subscribe(:deployments)
        Broadcaster.subscribe(:alerts)
        schedule_refresh()
      end

      {:ok,
       socket
       |> assign(page_title: "Command Center")
       |> assign(:filters, %{project: nil, category: nil})
       |> assign(:filter_projects, filter_projects(socket.assigns.current_user))
       |> assign(:categories, Category.all())
       |> assign_empty_cluster()
       |> kick_cluster_refresh()}
    end
  end

  # The alert board's project/category filters live in the URL, so a filtered
  # board can be linked and survives a reload. Data loads here, not in mount,
  # so the first render already honours them.
  @impl true
  def handle_params(params, _uri, socket) do
    if Map.has_key?(socket.assigns, :filters) do
      {:noreply, socket |> assign(:filters, parse_filters(params)) |> load_data()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("filter", params, socket) do
    query =
      params
      |> Map.take(["project", "category"])
      |> Enum.reject(fn {_, v} -> v in [nil, ""] end)

    {:noreply, push_patch(socket, to: ~p"/dashboard?#{query}")}
  end

  @doc false
  def parse_filters(params) do
    category =
      Enum.find(Category.all(), &(Atom.to_string(&1) == params["category"]))

    project =
      case params["project"] do
        slug when is_binary(slug) and slug != "" -> slug
        _ -> nil
      end

    %{project: project, category: category}
  end

  defp filter_projects(actor) do
    {:ok, projects} =
      safe(Ash.Query.sort(Project, :slug), actor: actor, page: false)

    Enum.map(projects, & &1.slug)
  end

  defp alert_query(action, filters, actor) do
    Alert
    |> Ash.Query.for_read(action, %{project: filters.project, category: filters.category}, actor: actor)
    |> Ash.Query.load(:project)
  end

  defp owner_slug(%{project: %{slug: slug}}), do: slug
  defp owner_slug(_), do: nil

  @impl true
  def handle_info(:refresh, socket) do
    schedule_refresh()
    {:noreply, socket |> load_data() |> kick_cluster_refresh()}
  end

  def handle_info({topic, _payload}, socket) when topic in [:metrics, :health, :deployments, :alerts] do
    {:noreply, load_data(socket)}
  end

  def handle_info({ref, %{nodes: _} = cluster_data}, %{assigns: %{cluster_task_ref: ref}} = socket) do
    Process.demonitor(ref, [:flush])
    {:noreply, apply_cluster_data(socket, cluster_data)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{assigns: %{cluster_task_ref: ref}} = socket) do
    {:noreply, assign(socket, cluster_task_ref: nil)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp schedule_refresh do
    Process.send_after(self(), :refresh, @refresh_interval)
  end

  defp load_data(socket) do
    # SafeRead degrades gracefully on transient DB errors — Playbook P7/P8.
    actor = socket.assigns.current_user
    {:ok, servers} = safe(Server, actor: actor, page: false)
    {:ok, vms} = safe(Vm, actor: actor, page: false)
    {:ok, metrics} = safe(MetricHelpers.recent_query(), actor: actor, page: false)
    {:ok, health_checks} = safe(HealthCheck, actor: actor, page: false)
    filters = socket.assigns.filters
    {:ok, active_alerts} = safe(alert_query(:active, filters, actor), actor: actor, page: false)

    {:ok, recent_alerts_raw} =
      safe(alert_query(:recent, filters, actor), actor: actor, page: false)

    recent_alerts = Enum.take(recent_alerts_raw, 20)

    active_deployments_query =
      Ash.Query.filter(OpsCenter.Domain.Deployment, status in [:pending, :building, :deploying])

    {:ok, active_deployments} = safe(active_deployments_query, actor: actor, page: false)

    critical_checks = health_checks |> Enum.filter(&(&1.status == :critical)) |> Enum.take(10)
    failing_checks = Enum.filter(health_checks, &(&1.status in [:warning, :critical]))

    online_servers = Enum.count(servers, &(&1.status == :online))
    running_vms = Enum.count(vms, &(&1.status == :running))

    overall_status =
      cond do
        length(critical_checks) > 0 -> :critical
        online_servers < length(servers) -> :warning
        true -> :healthy
      end

    enriched_servers = MetricHelpers.enrich_servers(servers, metrics, vms)

    # Build compact app health list from health checks with metadata
    app_health_checks =
      Enum.filter(health_checks, &(&1.check_type == :http && &1.metadata != %{}))

    project_ids =
      app_health_checks |> Enum.map(& &1.project_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    projects =
      if project_ids == [] do
        %{}
      else
        query = Ash.Query.filter(Project, id in ^project_ids)
        {:ok, list} = safe(query, actor: socket.assigns.current_user)
        Map.new(list, &{&1.id, &1})
      end

    app_health =
      Enum.map(app_health_checks, fn check ->
        project = Map.get(projects, check.project_id)
        vm = check.metadata["vm"] || %{}
        cluster = check.metadata["cluster"] || %{}

        %{
          name: project && project.name,
          slug: project && project.slug,
          project_id: check.project_id,
          status: check.status,
          response_time_ms: check.response_time_ms,
          uptime_seconds: vm["uptime_seconds"],
          process_count: vm["process_count"],
          memory_mb: get_in(vm, ["memory_mb", "total"]),
          run_queue: vm["run_queue"],
          cluster_connected: cluster["connected_count"],
          cluster_missing: (cluster["missing_nodes"] || []) != [],
          checks_failing:
            check.metadata["checks"]
            |> Kernel.||(%{})
            |> Enum.any?(fn {_k, v} -> v["status"] != "ok" end)
        }
      end)

    assign(socket,
      servers: enriched_servers,
      vms: vms,
      active_deployments: active_deployments,
      critical_checks: critical_checks,
      failing_checks: failing_checks,
      health_checks: health_checks,
      active_alerts: active_alerts,
      recent_alerts: recent_alerts,
      online_servers: online_servers,
      running_vms: running_vms,
      total_servers: length(servers),
      total_vms: length(vms),
      overall_status: overall_status,
      app_health: app_health
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header title="Command Center" subtitle="Operational overview // All sectors" />

    <%!-- Overall Status --%>
    <div class={[
      "alert mb-6",
      @overall_status == :healthy && "alert-success",
      @overall_status == :warning && "alert-warning",
      @overall_status == :critical && "alert-error"
    ]}>
      <.icon name={status_icon(@overall_status)} class="size-5" />
      <span class="font-bold tracking-wider text-sm">{status_text(@overall_status)}</span>
    </div>

    <%!-- Quick Stats --%>
    <div class="stats shadow w-full mb-6">
      <.stat_card
        title="Nodes"
        value={"#{@online_servers}/#{@total_servers}"}
        description="operational"
        icon_name="hero-server"
      />
      <.stat_card
        title="Containers"
        value={@running_vms}
        description="active"
        icon_name="hero-cpu-chip"
      />
      <.stat_card
        title="Strike Ops"
        value={length(@active_deployments)}
        description="in flight"
        icon_name="hero-rocket-launch"
      />
      <.stat_card
        title="Threats"
        value={length(@critical_checks)}
        description="critical"
        icon_name="hero-exclamation-triangle"
      />
    </div>

    <%!-- Cluster Mesh --%>
    <div class="flex items-center gap-2 mb-3">
      <span class="text-primary/40 text-xs font-bold">//</span>
      <h2 class="text-sm font-bold tracking-wider text-primary uppercase">
        Cluster Mesh ({@cluster_connected}/{@cluster_total})
      </h2>
      <span class="flex-1 h-px bg-primary/10"></span>
      <span
        :if={@cluster_reporter}
        class="text-xs text-base-content/30 font-mono"
        title="Reported by this Fusebox node"
      >
        via {inspect(@cluster_reporter)}
      </span>
      <span
        :if={@has_version_drift}
        class="badge badge-warning badge-sm font-mono uppercase tracking-wider"
      >
        version drift
      </span>
    </div>
    <div :if={@cluster_error} class="alert alert-warning alert-sm mb-3">
      <.icon name="hero-signal-slash" class="size-4" />
      <span class="text-xs font-mono">{@cluster_error}</span>
    </div>
    <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-3 mb-6">
      <div
        :for={entry <- @cluster_nodes}
        class={[
          "cyber-card p-3 flex items-center gap-3",
          entry.status == :connected && "border border-success/20",
          entry.status == :disconnected && "border border-error/30 bg-error/5"
        ]}
      >
        <div class={[
          "size-2 rounded-full shrink-0",
          entry.status == :connected && "bg-success cyber-status-dot",
          entry.status == :disconnected && "bg-error"
        ]}>
        </div>
        <.icon name={role_icon(entry.role)} class="size-4 text-primary/40 shrink-0" />
        <div class="flex-1 min-w-0">
          <div class="flex items-center gap-2">
            <span class="text-sm font-medium text-primary/80 tracking-wider truncate">
              {entry.name}
            </span>
            <span :if={entry[:self]} class="badge badge-ghost badge-xs">self</span>
          </div>
          <div class="flex items-center gap-2 mt-0.5">
            <span
              :if={entry.version}
              class={[
                "text-xs font-mono",
                entry[:version_stale] && "text-warning",
                !entry[:version_stale] && "text-base-content/40"
              ]}
            >
              v{entry.version}
            </span>
            <span
              :if={entry[:version_stale]}
              class="text-xs text-warning font-mono"
            >
              (stale)
            </span>
            <span
              :if={entry[:vm_count] && entry.vm_count > 0}
              class="text-xs text-base-content/40 font-mono"
            >
              {entry.vm_count} VMs
            </span>
            <span :if={entry.status == :disconnected} class="text-xs text-error font-mono">
              unreachable
            </span>
          </div>
        </div>
        <span class={[
          "badge badge-xs font-mono uppercase shrink-0",
          entry.status == :connected && "badge-success",
          entry.status == :disconnected && "badge-error"
        ]}>
          {entry.status}
        </span>
      </div>
    </div>

    <%!-- Application Health --%>
    <div :if={@app_health != []} class="mb-6">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h2 class="text-sm font-bold tracking-wider text-primary uppercase">
          Application Health ({length(@app_health)})
        </h2>
        <span class="flex-1 h-px bg-primary/10"></span>
      </div>
      <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-4 gap-3">
        <.link
          :for={app <- @app_health}
          navigate={"/missions/#{app.slug}"}
          class={[
            "cyber-card p-3 flex items-center gap-3 hover:bg-base-200/50 transition-colors",
            app.status == :passing && "border border-success/20",
            app.status == :warning && "border border-warning/30 bg-warning/5",
            app.status == :critical && "border border-error/30 bg-error/5"
          ]}
        >
          <div class={[
            "size-2 rounded-full shrink-0",
            app.status == :passing && "bg-success cyber-status-dot",
            app.status == :warning && "bg-warning",
            app.status == :critical && "bg-error"
          ]}>
          </div>
          <div class="flex-1 min-w-0">
            <div class="text-sm font-medium text-primary/80 tracking-wider truncate">
              {app.name || app.slug}
            </div>
            <div class="flex items-center gap-2 mt-0.5 text-xs text-base-content/40 font-mono">
              <span :if={app.response_time_ms}>{app.response_time_ms}ms</span>
              <span :if={app.uptime_seconds}>{format_uptime(app.uptime_seconds)}</span>
              <span :if={app.memory_mb}>{app.memory_mb}MB</span>
              <span :if={app.run_queue && app.run_queue > 0} class="text-warning">
                runq:{app.run_queue}
              </span>
              <span :if={app.cluster_missing} class="text-warning">cluster!</span>
              <span :if={app.checks_failing} class="text-error">check!</span>
            </div>
          </div>
          <span class={[
            "badge badge-xs font-mono uppercase shrink-0",
            app.status == :passing && "badge-success",
            app.status == :warning && "badge-warning",
            app.status == :critical && "badge-error"
          ]}>
            {app.status}
          </span>
        </.link>
      </div>
    </div>

    <%!-- Alert board filters: project (owned or affected) and category --%>
    <.form for={%{}} id="alert-filters" phx-change="filter" class="flex items-center gap-2 mb-3">
      <select name="project" class="select select-xs select-bordered font-mono">
        <option value="">all projects</option>
        <option :for={slug <- @filter_projects} value={slug} selected={@filters.project == slug}>
          {slug}
        </option>
      </select>
      <select name="category" class="select select-xs select-bordered font-mono">
        <option value="">all categories</option>
        <option :for={c <- @categories} value={c} selected={@filters.category == c}>
          {c}
        </option>
      </select>
    </.form>

    <%!-- Active Alerts --%>
    <div :if={@active_alerts != []} class="mb-6">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-error/40 text-xs font-bold">//</span>
        <h2 class="text-sm font-bold tracking-wider text-error uppercase">
          Active Alerts ({length(@active_alerts)})
        </h2>
        <span class="flex-1 h-px bg-error/10"></span>
      </div>
      <div class="space-y-2">
        <div
          :for={alert <- @active_alerts}
          class={[
            "cyber-card p-4 border-l-4",
            alert.severity == :critical && "border-l-error bg-error/10",
            alert.severity == :warning && "border-l-warning bg-warning/10"
          ]}
        >
          <div class="flex items-center justify-between">
            <div class="flex items-center gap-3">
              <span class={[
                "badge badge-sm font-mono uppercase",
                alert.severity == :critical && "badge-error",
                alert.severity == :warning && "badge-warning"
              ]}>
                {alert.severity}
              </span>
              <span class="font-medium text-primary/90 tracking-wider text-sm">
                {alert.service_name}
              </span>
              <span class="text-xs text-base-content/50">
                {format_alert_type(alert.alert_type)}
              </span>
              <span class="badge badge-ghost badge-xs font-mono">{alert.category}</span>
              <span :if={owner_slug(alert)} class="badge badge-outline badge-xs font-mono">
                {owner_slug(alert)}
              </span>
            </div>
            <div class="flex items-center gap-4 text-xs text-base-content/50">
              <span class="font-mono">
                {alert.consecutive_failures} failures
              </span>
              <span :if={alert.first_failed_at}>
                since {format_relative(alert.first_failed_at)}
              </span>
              <span :if={alert.notified_at} class="badge badge-ghost badge-xs">
                notified
              </span>
            </div>
          </div>
          <p :if={alert.message} class="text-xs text-base-content/60 mt-1 ml-20 font-mono">
            {alert.message}
          </p>
        </div>
      </div>
    </div>

    <%!-- Active Deployments --%>
    <div :if={@active_deployments != []} class="mb-6">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h2 class="text-sm font-bold tracking-wider text-primary uppercase">Active Strike Ops</h2>
        <span class="flex-1 h-px bg-primary/10"></span>
      </div>
      <div class="space-y-3">
        <.deployment_progress :for={deployment <- @active_deployments} deployment={deployment} />
      </div>
    </div>

    <%!-- Node Status --%>
    <div class="flex items-center gap-2 mb-3">
      <span class="text-primary/40 text-xs font-bold">//</span>
      <h2 class="text-sm font-bold tracking-wider text-primary uppercase">Node Status</h2>
      <span class="flex-1 h-px bg-primary/10"></span>
    </div>
    <div :if={@servers != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-4 gap-4 mb-6">
      <div
        :for={server <- @servers}
        class={[
          "cyber-card p-4",
          server.status == :online && "bg-success/10 border border-success/30",
          server.status == :offline && "bg-error/10 border border-error/30",
          server.status in [:draining, :maintenance] && "bg-warning/10 border border-warning/30"
        ]}
      >
        <div class="flex items-center justify-between mb-3">
          <p class="font-medium text-primary/80 tracking-wider">{server.name}</p>
          <.status_badge status={server.status} />
        </div>
        <div class="grid grid-cols-3 gap-2">
          <.metric_gauge label="CPU" value={Map.get(server, :cpu_percent, 0.0)} />
          <.metric_gauge label="MEM" value={Map.get(server, :memory_percent, 0.0)} />
          <.metric_gauge label="DSK" value={Map.get(server, :disk_percent, 0.0)} />
        </div>
      </div>
    </div>
    <.empty_state :if={@servers == []} message="No nodes registered" icon_name="hero-server" />

    <%!-- Health Checks --%>
    <div class="flex items-center gap-2 mb-3">
      <span class="text-primary/40 text-xs font-bold">//</span>
      <h2 class="text-sm font-bold tracking-wider text-primary uppercase">Health Checks</h2>
      <span class="flex-1 h-px bg-primary/10"></span>
    </div>
    <div :if={@health_checks != []} class="mb-6">
      <.health_grid checks={@health_checks} />
    </div>
    <.empty_state
      :if={@health_checks == []}
      message="No health check data acquired // Awaiting telemetry"
      icon_name="hero-heart"
    />

    <%!-- Failing Checks --%>
    <div :if={@failing_checks != []} class="mb-6">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-error/40 text-xs font-bold">//</span>
        <h2 class="text-sm font-bold tracking-wider text-error uppercase">Failing Checks</h2>
        <span class="flex-1 h-px bg-error/10"></span>
      </div>
      <div class="space-y-2">
        <div :for={check <- @failing_checks} class="alert alert-error alert-sm">
          <.icon name="hero-exclamation-circle" class="size-4" />
          <span class="uppercase text-xs tracking-wider">
            {check.output || "#{check.check_type} CHECK #{check.status}"}
          </span>
        </div>
      </div>
    </div>

    <%!-- Alert History --%>
    <div class="flex items-center gap-2 mb-3">
      <span class="text-primary/40 text-xs font-bold">//</span>
      <h2 class="text-sm font-bold tracking-wider text-primary uppercase">
        Alert History (last 20)
      </h2>
      <span class="flex-1 h-px bg-primary/10"></span>
    </div>
    <div :if={@recent_alerts != []} class="overflow-x-auto">
      <table class="table table-xs">
        <thead>
          <tr class="text-xs uppercase tracking-wider text-base-content/50">
            <th>Status</th>
            <th>Severity</th>
            <th>Service</th>
            <th>Type</th>
            <th>Failures</th>
            <th>Started</th>
            <th>Resolved</th>
            <th>Duration</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={alert <- @recent_alerts} class="hover">
            <td>
              <span class={[
                "badge badge-xs font-mono",
                alert.status == :active && "badge-error",
                alert.status == :resolved && "badge-success",
                alert.status == :acknowledged && "badge-info"
              ]}>
                {alert.status}
              </span>
            </td>
            <td>
              <span class={[
                "text-xs",
                alert.severity == :critical && "text-error",
                alert.severity == :warning && "text-warning"
              ]}>
                {alert.severity}
              </span>
            </td>
            <td class="font-mono text-xs">{alert.service_name}</td>
            <td class="text-xs">{format_alert_type(alert.alert_type)}</td>
            <td class="font-mono text-xs">{alert.consecutive_failures}</td>
            <td class="text-xs text-base-content/60">
              {format_time(alert.first_failed_at)}
            </td>
            <td class="text-xs text-base-content/60">
              {format_time(alert.resolved_at)}
            </td>
            <td class="font-mono text-xs">
              {format_duration(alert.first_failed_at, alert.resolved_at)}
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <.empty_state
      :if={@recent_alerts == []}
      message="No alert history // System nominal"
      icon_name="hero-shield-check"
    />
    """
  end

  defp assign_empty_cluster(socket) do
    assign(socket,
      cluster_nodes: [],
      cluster_connected: 0,
      cluster_total: 0,
      cluster_reporter: nil,
      cluster_error: nil,
      has_version_drift: false,
      cluster_task_ref: nil
    )
  end

  defp kick_cluster_refresh(socket) do
    if socket.assigns[:cluster_task_ref] do
      socket
    else
      task = Task.async(fn -> OpsCenter.ClusterStatus.gather() end)
      assign(socket, cluster_task_ref: task.ref)
    end
  end

  defp apply_cluster_data(socket, %{nodes: nodes, reporter: reporter, error: error}) do
    # Add friendly names to nodes
    nodes = Enum.map(nodes, &Map.put_new(&1, :name, node_label(&1)))

    cluster_connected = Enum.count(nodes, &(&1.status == :connected))
    cluster_total = length(nodes)

    nodes =
      Enum.map(nodes, fn entry ->
        latest = latest_version_for_role(nodes, entry.role)

        Map.put(
          entry,
          :version_stale,
          entry.version != nil and latest != nil and entry.version != latest
        )
      end)

    has_version_drift = Enum.any?(nodes, & &1.version_stale)

    assign(socket,
      cluster_nodes: nodes,
      cluster_connected: cluster_connected,
      cluster_total: cluster_total,
      cluster_reporter: reporter,
      cluster_error: error,
      has_version_drift: has_version_drift,
      cluster_task_ref: nil
    )
  end

  defp node_label(%{role: role, node: node}) do
    node_str = Atom.to_string(node)

    case role do
      :build_agent ->
        "Build Agent"

      :fusebox ->
        case node_host_server(node_str) do
          nil -> "Fusebox (#{node_str})"
          server -> "Fusebox (#{server})"
        end

      :ops_center ->
        case node_host_server(node_str) do
          nil -> "OpsCenter (#{node_str})"
          server -> "OpsCenter (#{server})"
        end

      _ ->
        node_str
    end
  end

  defp latest_version_for_role(nodes, role) do
    nodes
    |> Enum.filter(&(&1.role == role and &1.version != nil))
    |> Enum.frequencies_by(& &1.version)
    |> Enum.max_by(fn {_v, count} -> count end, fn -> {nil, 0} end)
    |> elem(0)
  end

  defp role_icon(:ops_center), do: "hero-command-line"
  defp role_icon(:fusebox), do: "hero-server-stack"
  defp role_icon(:build_agent), do: "hero-wrench-screwdriver"

  defp status_icon(:healthy), do: "hero-check-circle"
  defp status_icon(:warning), do: "hero-exclamation-triangle"
  defp status_icon(:critical), do: "hero-x-circle"

  defp status_text(:healthy), do: "ALL SYSTEMS NOMINAL"
  defp status_text(:warning), do: "DEGRADED OPERATIONS"
  defp status_text(:critical), do: "CRITICAL THREAT DETECTED"

  # (nil clause removed: Elixir 1.20's type system proves every caller passes a
  # loaded integer uptime, so the nil fallback was unreachable)
  defp format_uptime(seconds) when is_integer(seconds) do
    cond do
      seconds < 3600 -> "#{div(seconds, 60)}m"
      seconds < 86_400 -> "#{div(seconds, 3600)}h"
      true -> "#{div(seconds, 86_400)}d"
    end
  end

  defp format_alert_type(type) do
    type |> to_string() |> String.replace("_", " ")
  end

  # (nil clause removed: Elixir 1.20's type system proves callers pass a parsed
  # %DateTime{}, so the nil fallback was unreachable)
  defp format_relative(dt) do
    diff = DateTime.diff(DateTime.utc_now(), dt, :second)

    cond do
      diff < 60 -> "#{diff}s ago"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3600)}h #{div(rem(diff, 3600), 60)}m ago"
      true -> "#{div(diff, 86_400)}d ago"
    end
  end

  defp format_time(nil), do: "-"

  defp format_time(dt) do
    Calendar.strftime(dt, "%m-%d %H:%M")
  end

  defp format_duration(nil, _), do: "-"
  defp format_duration(_, nil), do: "ongoing"

  defp format_duration(from, to) do
    diff = DateTime.diff(to, from, :second)

    cond do
      diff < 60 -> "#{diff}s"
      diff < 3600 -> "#{div(diff, 60)}m"
      true -> "#{div(diff, 3600)}h #{div(rem(diff, 3600), 60)}m"
    end
  end

  # Crash-proof read with `[]` fallback (Playbook P7/P8).
  defp safe(query_or_module, opts) do
    case OpsCenter.Ash.SafeRead.read(query_or_module, opts) do
      {:ok, list} ->
        {:ok, list}

      {:error, reason} ->
        require Logger

        Logger.warning("DashboardLive.safe read failed: #{inspect(reason)}")
        {:ok, []}
    end
  end

  # `name@ip` → the server owning `ip` per OpsCenter.Topology (WireGuard mgmt
  # IP or an address in its fc-bridge /24), or nil.
  defp node_host_server(node_str) do
    case String.split(node_str, "@", parts: 2) do
      [_, host] -> OpsCenter.Topology.server_for_ip(host)
      _ -> nil
    end
  end
end

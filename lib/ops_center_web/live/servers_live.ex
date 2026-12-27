defmodule OpsCenterWeb.ServersLive do
  @moduledoc """
  Servers, with three tabs (B-5397): Servers (this module), VMs
  (`ServersLive.VmsTab`, was `/vms`) and Services (`ServersLive.ServicesTab`:
  the cluster mesh and capacity per server, was Atlas and part of
  `/dashboard`). The tab is `?tab=` in the URL.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenterWeb.ServersLive.ServicesTab
  alias OpsCenterWeb.ServersLive.VmsTab

  @tabs [servers: "Servers", vms: "VMs", services: "Services"]

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        if connected?(socket) do
          Broadcaster.subscribe(:vms)
          Broadcaster.subscribe(:fusebox_vm_events)
          Broadcaster.subscribe(:replicas)
        end

        servers =
          case SafeRead.read(OpsCenter.Domain.Server, actor: socket.assigns.current_user) do
            {:ok, rows} -> rows
            _ -> []
          end

        # Off-mesh project nodes (B-436): no fusebox/heartbeat, so they are not
        # `Server` rows — their reporter-fed ProjectNodeStatus is the only truth.
        project_nodes =
          case SafeRead.read(
                 Ash.Query.for_read(OpsCenter.Domain.ProjectNodeStatus, :latest),
                 actor: socket.assigns.current_user
               ) do
            {:ok, rows} -> rows
            _ -> []
          end

        {:ok,
         assign(socket,
           page_title: OpsCenterWeb.Nav.title(:servers),
           servers: servers,
           project_nodes: project_nodes,
           tab: :servers
         )}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    if Map.has_key?(socket.assigns, :servers) do
      tab = tab_param(params, @tabs)
      {:noreply, socket |> assign(:tab, tab) |> load_tab(tab)}
    else
      {:noreply, socket}
    end
  end

  defp load_tab(socket, :vms), do: VmsTab.load(socket)
  defp load_tab(socket, :services), do: ServicesTab.load(socket)
  defp load_tab(socket, :servers), do: socket

  @impl true
  def handle_info({ref, %{nodes: _} = mesh}, %{assigns: %{mesh_task_ref: ref}} = socket) do
    Process.demonitor(ref, [:flush])
    {:noreply, ServicesTab.apply_mesh(socket, mesh)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{assigns: %{mesh_task_ref: ref}} = socket),
    do: {:noreply, ServicesTab.mesh_down(socket)}

  def handle_info(msg, %{assigns: %{tab: :vms}} = socket), do: {:noreply, VmsTab.handle_message(msg, socket)}

  # The tab was left during its pause: end the pause, so it follows again on return.
  def handle_info(:reload_vms, socket), do: {:noreply, assign(socket, :vms_reload, nil)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  # needs_login or ≥3 consecutive failures = warning; a report older than 3h
  # means the node's reporter went dark.
  defp node_status(pns) do
    stale_report? =
      is_nil(pns.reported_at) or
        DateTime.diff(DateTime.utc_now(), pns.reported_at, :hour) >= 3

    cond do
      stale_report? -> :offline
      pns.needs_login || (pns.consecutive_failures || 0) >= 3 -> :warning
      true -> :online
    end
  end

  defp ago(nil), do: "---"

  defp ago(%DateTime{} = dt) do
    minutes = DateTime.diff(DateTime.utc_now(), dt, :minute)

    cond do
      minutes < 1 -> "just now"
      minutes < 60 -> "#{minutes}m ago"
      minutes < 48 * 60 -> "#{div(minutes, 60)}h ago"
      true -> "#{div(minutes, 60 * 24)}d ago"
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:servers)}
      subtitle="The machines that run your missions."
    />

    <.page_tabs path="/servers" tabs={tabs()} active={@tab} />

    <VmsTab.tab :if={@tab == :vms} vms={@vms} />

    <ServicesTab.tab
      :if={@tab == :services}
      capacity={@capacity}
      mesh_nodes={@mesh_nodes}
      mesh_reporter={@mesh_reporter}
      mesh_error={@mesh_error}
      mesh_version_drift={@mesh_version_drift}
    />

    <div
      :if={@tab == :servers and @servers != []}
      class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4"
    >
      <.dossier_card
        :for={server <- @servers}
        title={server.name}
        subtitle={server.role}
        status={server.status}
        navigate={"/servers/#{server.id}"}
      >
        <:field label="Type">{host_type_label(server)}</:field>
        <:field label="IP Address">{server.ip_address}</:field>
        <:field label="WireGuard">{server.wireguard_ip || "off-mesh"}</:field>
        <:field label="CPU">{server.cpu_count || "---"} cores</:field>
        <:field label="Memory">{server.memory_gb || "---"} GB</:field>
      </.dossier_card>
    </div>
    <div :if={@tab == :servers and @servers == []} id="servers-empty">
      <.empty_state message="No servers yet." icon_name="hero-server">
        <:action>
          A server shows here once it runs the host agent.
          <a
            href={OpsCenterWeb.FirstRun.doc_url(:servers)}
            target="_blank"
            rel="noopener"
            class="link link-primary"
          >
            Open the host setup guide
          </a>
        </:action>
      </.empty_state>
    </div>

    <div :if={@tab == :servers and @project_nodes != []} class="mt-10">
      <.page_header
        title="Single-mission servers"
        subtitle="Servers outside the shared fleet that run one mission each."
      />
      <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
        <.dossier_card
          :for={pns <- @project_nodes}
          title={pns.node}
          subtitle={"#{pns.project_slug || "---"} // scraper"}
          status={node_status(pns)}
        >
          <:field label="Needs login">{if pns.needs_login, do: "YES", else: "no"}</:field>
          <:field label="Consecutive failures">{pns.consecutive_failures || 0}</:field>
          <:field label="Last success">{ago(pns.last_success_at)}</:field>
          <:field label="Last run">{ago(pns.last_run_at)}</:field>
          <:field label="Reported">{ago(pns.reported_at)}</:field>
          <:field label="Last error">{pns.last_error || "---"}</:field>
        </.dossier_card>
      </div>
    </div>
    """
  end

  defp tabs, do: @tabs

  # B-3043: say what can act on the host, not just its kind.
  defp host_type_label(%{host_type: :vm}), do: "VM (no fusebox)"
  defp host_type_label(_), do: "Server (fusebox)"
end

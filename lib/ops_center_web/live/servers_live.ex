defmodule OpsCenterWeb.ServersLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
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
           project_nodes: project_nodes
         )}
    end
  end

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

    <div :if={@servers != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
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
    <.empty_state
      :if={@servers == []}
      message="No nodes registered // Deploy hardware to initialize"
      icon_name="hero-server"
    />

    <div :if={@project_nodes != []} class="mt-10">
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

  # B-3043: say what can act on the host, not just its kind.
  defp host_type_label(%{host_type: :vm}), do: "VM (no fusebox)"
  defp host_type_label(_), do: "Server (fusebox)"
end

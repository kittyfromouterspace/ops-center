defmodule OpsCenterWeb.ServersLive.ServicesTab do
  @moduledoc """
  The Services tab of Servers (B-5397): the cluster mesh (OpsCenter, Fusebox
  and build-agent nodes, moved from the old `/dashboard`) and the capacity
  of each server (replicas, healthy replicas, database primaries and the
  WireGuard address, from the old Atlas page).

  The mesh is gathered in a task (`OpsCenter.ClusterStatus.gather/0` makes
  RPC calls); `ServersLive` forwards the task's reply to `apply_mesh/2`.
  """
  use OpsCenterWeb, :html

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Database
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server

  @doc "Assigns the capacity rows and starts the mesh task."
  def load(socket) do
    # authz: fleet-operator only (require_infrastructure_access in ServersLive.mount)
    servers = safe(SafeRead.read(Server, authorize?: false))
    databases = safe(SafeRead.read(Database, authorize?: false))
    replicas = safe(SafeRead.read(ReplicaState, authorize?: false))

    capacity =
      for s <- servers do
        on_server = Enum.filter(replicas, &(&1.server_id == s.id))

        %{
          server: s,
          replicas: length(on_server),
          healthy: Enum.count(on_server, &(&1.health == :ok)),
          databases_primary: Enum.count(databases, &(&1.primary_server_id == s.id))
        }
      end

    socket
    |> assign(:capacity, capacity)
    |> assign_new(:mesh_nodes, fn -> [] end)
    |> assign_new(:mesh_reporter, fn -> nil end)
    |> assign_new(:mesh_error, fn -> nil end)
    |> assign_new(:mesh_version_drift, fn -> false end)
    |> assign_new(:mesh_task_ref, fn -> nil end)
    |> kick_mesh()
  end

  defp kick_mesh(%{assigns: %{mesh_task_ref: ref}} = socket) when ref != nil, do: socket

  defp kick_mesh(socket) do
    task = Task.async(fn -> OpsCenter.ClusterStatus.gather() end)
    assign(socket, :mesh_task_ref, task.ref)
  end

  @doc "Applies `OpsCenter.ClusterStatus.gather/0`'s result."
  def apply_mesh(socket, %{nodes: nodes, reporter: reporter, error: error}) do
    nodes = Enum.map(nodes, &Map.put_new(&1, :name, node_label(&1)))

    nodes =
      for entry <- nodes do
        latest = latest_version_for_role(nodes, entry.role)

        Map.put(
          entry,
          :version_stale,
          entry.version != nil and latest != nil and entry.version != latest
        )
      end

    assign(socket,
      mesh_nodes: nodes,
      mesh_reporter: reporter,
      mesh_error: error,
      mesh_version_drift: Enum.any?(nodes, & &1.version_stale),
      mesh_task_ref: nil
    )
  end

  @doc "The mesh task ended without a reply."
  def mesh_down(socket), do: assign(socket, :mesh_task_ref, nil)

  defp node_label(%{role: role, node: node}) do
    node_str = Atom.to_string(node)

    case role do
      :build_agent -> "Build agent"
      :fusebox -> "Fusebox (#{node_host_server(node_str) || node_str})"
      :ops_center -> "OpsCenter (#{node_host_server(node_str) || node_str})"
      _ -> node_str
    end
  end

  # `name@ip` → the server owning `ip` per OpsCenter.Topology, or nil.
  defp node_host_server(node_str) do
    case String.split(node_str, "@", parts: 2) do
      [_, host] -> OpsCenter.Topology.server_for_ip(host)
      _ -> nil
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
  defp role_icon(_), do: "hero-cube"

  defp safe({:ok, rows}), do: rows
  defp safe(_), do: []

  attr :capacity, :list, required: true
  attr :mesh_nodes, :list, required: true
  attr :mesh_reporter, :any, default: nil
  attr :mesh_error, :string, default: nil
  attr :mesh_version_drift, :boolean, default: false

  def tab(assigns) do
    assigns =
      assign(assigns, :mesh_connected, Enum.count(assigns.mesh_nodes, &(&1.status == :connected)))

    ~H"""
    <section id="cluster-mesh" class="mb-8">
      <div class="flex flex-wrap items-center gap-2 mb-3">
        <h2 class="text-sm font-bold tracking-wider text-primary">
          Cluster mesh ({@mesh_connected}/{length(@mesh_nodes)} connected)
        </h2>
        <span :if={@mesh_reporter} class="text-xs text-base-content/70 font-mono">
          reported by {inspect(@mesh_reporter)}
        </span>
        <.status_badge :if={@mesh_version_drift} status={:drift} label="Version drift" />
      </div>
      <div :if={@mesh_error} class="alert alert-warning alert-sm mb-3">
        <.icon name="hero-signal-slash" class="size-4" />
        <span class="text-xs font-mono">{@mesh_error}</span>
      </div>
      <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-3">
        <div
          :for={entry <- @mesh_nodes}
          class={[
            "cyber-card p-3 flex items-center gap-3",
            entry.status == :connected && "border border-success/20",
            entry.status == :disconnected && "border border-error/30 bg-error/5"
          ]}
        >
          <.icon name={role_icon(entry.role)} class="size-4 text-primary/70 shrink-0" />
          <div class="flex-1 min-w-0">
            <div class="flex items-center gap-2">
              <span class="text-sm font-medium truncate">{entry.name}</span>
              <.status_badge :if={entry[:self]} status={:none} label="This node" />
            </div>
            <div class="flex flex-wrap items-center gap-2 mt-0.5 text-xs font-mono text-base-content/70">
              <span :if={entry.version} class={entry[:version_stale] && "text-warning"}>
                v{entry.version}{if entry[:version_stale], do: " (behind)"}
              </span>
              <span :if={(entry[:vm_count] || 0) > 0}>{entry.vm_count} VMs</span>
            </div>
          </div>
          <.status_badge status={if entry.status == :connected, do: :online, else: :offline} />
        </div>
      </div>
      <.empty_state
        :if={@mesh_nodes == [] and is_nil(@mesh_error)}
        message="Asking the cluster which nodes are connected…"
        icon_name="hero-signal"
      />
    </section>

    <section id="capacity">
      <h2 class="text-sm font-bold tracking-wider text-primary mb-3">Capacity</h2>
      <div :if={@capacity != []} class="cyber-card overflow-x-auto">
        <.table id="capacity-table" rows={@capacity}>
          <:col :let={c} label="Server">
            <.link navigate={"/servers/#{c.server.id}"} class="link link-hover font-mono">
              {c.server.name}
            </.link>
          </:col>
          <:col :let={c} label="Status"><.status_badge status={c.server.status} /></:col>
          <:col :let={c} label="Replicas (healthy / all)">{c.healthy} / {c.replicas}</:col>
          <:col :let={c} label="Database primaries">{c.databases_primary}</:col>
          <:col :let={c} label="CPU">{c.server.cpu_count || "—"}</:col>
          <:col :let={c} label="Memory">
            {(c.server.memory_gb && "#{c.server.memory_gb} GB") || "—"}
          </:col>
          <:col :let={c} label="WireGuard">{c.server.wireguard_ip || "off the mesh"}</:col>
        </.table>
      </div>
      <.empty_state :if={@capacity == []} message="No servers yet." icon_name="hero-server" />
    </section>
    """
  end
end

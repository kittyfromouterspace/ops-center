defmodule OpsCenterWeb.AtlasLive do
  @moduledoc """
  Infrastructure Atlas — physical reality, not project-scoped.

  Shows servers, host services, the database cluster, and overall
  capacity utilisation across the fleet. Admin-only.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Database
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        {:ok,
         socket
         |> assign(:page_title, OpsCenterWeb.Nav.title(:atlas))
         |> load_data()}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, load_data(socket)}

  defp load_data(socket) do
    # authz: fleet-operator only (require_infrastructure_access in mount)
    servers = safe(SafeRead.read(Server, authorize?: false))
    databases = safe(SafeRead.read(Database, authorize?: false))
    replicas = safe(SafeRead.read(ReplicaState, authorize?: false))

    server_load =
      Enum.map(servers, fn s ->
        replicas_on_server = Enum.count(replicas, &(&1.server_id == s.id))

        healthy_replicas =
          Enum.count(replicas, &(&1.server_id == s.id && &1.health == :ok))

        databases_primary = Enum.count(databases, &(&1.primary_server_id == s.id))

        %{
          server: s,
          replicas: replicas_on_server,
          healthy: healthy_replicas,
          databases_primary: databases_primary
        }
      end)

    socket
    |> assign(:servers, servers)
    |> assign(:server_load, server_load)
    |> assign(:databases, databases)
    |> assign(:total_replicas, length(replicas))
    |> assign(:total_databases, length(databases))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:atlas)}
      subtitle="Services and capacity on each server."
    >
      <:actions>
        <span class="badge badge-outline tracking-wider">
          {length(@servers)} nodes // {@total_replicas} replicas // {@total_databases} dbs
        </span>
        <button class="btn btn-sm btn-outline tracking-wider" phx-click="refresh">REFRESH</button>
      </:actions>
    </.page_header>

    <%!-- Servers band --%>
    <section class="mb-8">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h2 class="text-base font-bold tracking-wider uppercase text-primary glow-cyan">
          Bare-metal Nodes
        </h2>
        <span class="text-xs text-base-content/40 tracking-wider">
          Hosts, WireGuard mesh
        </span>
        <span class="flex-1 h-px bg-primary/10"></span>
      </div>

      <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
        <div :for={load <- @server_load} class="cyber-card p-4">
          <div class="flex items-center justify-between mb-3">
            <div>
              <h3 class="text-sm font-bold tracking-wider text-primary">
                {load.server.name}
              </h3>
              <p class="text-[0.6rem] tracking-wider text-base-content/40 uppercase">
                {load.server.role || "node"} // {load.server.hostname || "—"}
              </p>
            </div>
            <span class={"badge badge-sm " <> server_status_class(load.server.status)}>
              {load.server.status}
            </span>
          </div>
          <div class="hud-divider mb-3"></div>

          <div class="grid grid-cols-2 gap-2 text-xs font-mono">
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">CPU</div>
              <div>{load.server.cpu_count || "—"}</div>
            </div>
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">Memory</div>
              <div>{load.server.memory_gb && "#{load.server.memory_gb} GB"}</div>
            </div>
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">Disk</div>
              <div>{load.server.disk_gb && "#{load.server.disk_gb} GB"}</div>
            </div>
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">IP</div>
              <div>{load.server.ip_address || "—"}</div>
            </div>
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">WireGuard</div>
              <div>{load.server.wireguard_ip || "—"}</div>
            </div>
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">Last seen</div>
              <div>{format_time(load.server.last_seen_at)}</div>
            </div>
          </div>

          <div class="hud-divider my-3"></div>

          <div class="grid grid-cols-2 gap-2 text-xs font-mono">
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">Replicas</div>
              <div>
                <span class="text-success/80">{load.healthy}</span> / <span>{load.replicas}</span>
              </div>
            </div>
            <div>
              <div class="text-secondary/60 text-[0.55rem] tracking-widest uppercase">DB primary</div>
              <div>{load.databases_primary}</div>
            </div>
          </div>

          <div class="mt-3 flex justify-end">
            <.link
              navigate={"/servers/#{load.server.id}"}
              class="btn btn-xs btn-ghost text-primary/60 hover:text-primary tracking-widest"
            >
              INSPECT >>
            </.link>
          </div>
        </div>
      </div>

      <.empty_state
        :if={@servers == []}
        message="No servers registered"
        icon_name="hero-server"
      />
    </section>

    <%!-- Database cluster band --%>
    <section class="mb-8">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h2 class="text-base font-bold tracking-wider uppercase text-primary glow-cyan">
          Database Cluster
        </h2>
        <span class="text-xs text-base-content/40 tracking-wider">
          Patroni-managed Postgres
        </span>
        <span class="flex-1 h-px bg-primary/10"></span>
      </div>

      <div :if={@databases != []} class="cyber-card overflow-x-auto">
        <table class="table table-sm">
          <thead>
            <tr>
              <th class="uppercase text-xs tracking-wider">Database</th>
              <th class="uppercase text-xs tracking-wider">Owner</th>
              <th class="uppercase text-xs tracking-wider">Status</th>
              <th class="uppercase text-xs tracking-wider">Size</th>
              <th class="uppercase text-xs tracking-wider">Conns</th>
              <th class="uppercase text-xs tracking-wider">Lag</th>
              <th class="uppercase text-xs tracking-wider">Last backup</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={db <- @databases}>
              <td class="font-mono text-xs">{db.name}</td>
              <td class="font-mono text-xs">{db.owner || "—"}</td>
              <td>
                <span class={"badge badge-xs " <> db_status_class(db.status)}>
                  {db.status}
                </span>
              </td>
              <td class="text-xs">{db_size(db.size_mb)}</td>
              <td class="text-xs">{db.connection_count || 0}</td>
              <td class="text-xs">
                <span :if={db.replication_lag_seconds}>
                  {db.replication_lag_seconds}s
                </span>
                <span :if={!db.replication_lag_seconds} class="text-base-content/40">—</span>
              </td>
              <td class="text-xs">{format_time(db.last_backup_at)}</td>
            </tr>
          </tbody>
        </table>
      </div>

      <.empty_state
        :if={@databases == []}
        message="No databases registered"
        icon_name="hero-circle-stack"
      />
    </section>

    <%!-- Host services band (placeholders for now) --%>
    <section class="mb-8">
      <div class="flex items-center gap-2 mb-3">
        <span class="text-primary/40 text-xs font-bold">//</span>
        <h2 class="text-base font-bold tracking-wider uppercase text-primary glow-cyan">
          Host Services
        </h2>
        <span class="text-xs text-base-content/40 tracking-wider">
          HAProxy / Patroni / Fusebox / WireGuard
        </span>
        <span class="flex-1 h-px bg-primary/10"></span>
      </div>

      <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-4">
        <.dossier_card title="HAProxy" subtitle="L4 + L7 router">
          <:field label="Status">
            <span class="badge badge-success badge-sm">running</span>
          </:field>
          <:field label="Frontends">
            {Enum.count(@databases, & &1)}
          </:field>
        </.dossier_card>

        <.dossier_card title="Patroni" subtitle="Postgres HA">
          <:field label="Cluster">{(length(@databases) > 0 && "online") || "—"}</:field>
        </.dossier_card>

        <.dossier_card title="Fusebox" subtitle="VM control plane">
          <:field label="Nodes">2</:field>
        </.dossier_card>

        <.dossier_card title="WireGuard" subtitle="mesh VPN">
          <:field label="Peers">
            {Enum.count(@servers, &(&1.wireguard_ip != nil))}
          </:field>
        </.dossier_card>
      </div>

      <p class="text-xs text-base-content/40 italic mt-3 tracking-wider">
        Note: deep host-service telemetry is queued for a follow-up phase
        (surface live data from `Fusebox.HostServices`, etc.).
      </p>
    </section>
    """
  end

  defp safe({:ok, rows}), do: rows
  defp safe(_), do: []

  defp server_status_class(:online), do: "badge-success"
  defp server_status_class(:running), do: "badge-success"
  defp server_status_class(:draining), do: "badge-warning"
  defp server_status_class(:maintenance), do: "badge-warning"
  defp server_status_class(:offline), do: "badge-error"
  defp server_status_class(_), do: "badge-ghost"

  defp db_status_class(:online), do: "badge-success"
  defp db_status_class(:replicating), do: "badge-info"
  defp db_status_class(:degraded), do: "badge-warning"
  defp db_status_class(:offline), do: "badge-error"
  defp db_status_class(_), do: "badge-ghost"

  defp db_size(nil), do: "—"
  defp db_size(mb) when mb >= 1024, do: "#{Float.round(mb / 1024, 1)} GB"
  defp db_size(mb), do: "#{mb} MB"

  defp format_time(nil), do: "—"

  defp format_time(%DateTime{} = dt) do
    seconds_ago = DateTime.diff(DateTime.utc_now(), dt)

    cond do
      seconds_ago < 60 -> "#{seconds_ago}s ago"
      seconds_ago < 3600 -> "#{div(seconds_ago, 60)}m ago"
      seconds_ago < 86_400 -> "#{div(seconds_ago, 3600)}h ago"
      true -> "#{div(seconds_ago, 86_400)}d ago"
    end
  end

  defp format_time(%NaiveDateTime{} = ndt) do
    {:ok, dt} = DateTime.from_naive(ndt, "Etc/UTC")
    format_time(dt)
  end

  defp format_time(_), do: "—"
end

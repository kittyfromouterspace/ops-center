defmodule OpsCenterWeb.DatabaseLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Helpers, only: [format_bytes: 1]
  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Database
  alias OpsCenter.Infrastructure.PostgresMonitor
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        case SafeRead.get(Database, id, actor: socket.assigns.current_user) do
          {:ok, database} when not is_nil(database) ->
            if connected?(socket) do
              Broadcaster.subscribe(:metrics)
              Broadcaster.subscribe(:backups)
            end

            {:ok,
             assign(socket,
               page_title: database.name,
               database: database,
               active_tab: :overview,
               connections: nil,
               replication: nil,
               tables: nil,
               backups: nil
             )}

          _ ->
            {:ok,
             socket
             |> put_flash(:error, "DATASTORE NOT FOUND IN REGISTRY")
             |> push_navigate(to: ~p"/databases")}
        end
    end
  end

  @impl true
  def handle_info({:metrics, %{event: :database_stats_updated}}, socket) do
    case SafeRead.get(Database, socket.assigns.database.id, actor: socket.assigns.current_user) do
      {:ok, db} when not is_nil(db) -> {:noreply, assign(socket, database: db)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:backups, _}, socket) do
    if socket.assigns.active_tab == :backups do
      {:noreply,
       assign(socket,
         backups: fetch_backups(socket.assigns.database.name, socket.assigns.current_user)
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  # PostgreSQL-only tabs: ignore a crafted event for another engine's row.
  def handle_event("change_tab", %{"tab" => tab}, %{assigns: %{database: %{engine: engine}}} = socket)
      when engine != :postgresql and tab != "overview" do
    {:noreply, socket}
  end

  def handle_event("change_tab", %{"tab" => "connections"}, socket) do
    connections = fetch_connections(socket.assigns.database.name)
    {:noreply, assign(socket, active_tab: :connections, connections: connections)}
  end

  def handle_event("change_tab", %{"tab" => "replication"}, socket) do
    replication = fetch_replication()
    {:noreply, assign(socket, active_tab: :replication, replication: replication)}
  end

  def handle_event("change_tab", %{"tab" => "tables"}, socket) do
    tables = fetch_tables(socket.assigns.database.name)
    {:noreply, assign(socket, active_tab: :tables, tables: tables)}
  end

  def handle_event("change_tab", %{"tab" => "backups"}, socket) do
    backups = fetch_backups(socket.assigns.database.name, socket.assigns.current_user)
    {:noreply, assign(socket, active_tab: :backups, backups: backups)}
  end

  def handle_event("change_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, active_tab: String.to_existing_atom(tab))}
  end

  defp fetch_connections(db_name) do
    case PostgresMonitor.get_connections(db_name) do
      {:ok, conns} -> conns
      {:error, _} -> []
    end
  end

  defp fetch_replication do
    case PostgresMonitor.get_replication_status() do
      {:ok, status} -> status
      {:error, _} -> []
    end
  end

  defp fetch_tables(db_name) do
    case PostgresMonitor.get_table_sizes(db_name) do
      {:ok, tables} -> tables
      {:error, _} -> []
    end
  end

  defp fetch_backups(db_name, user) do
    case OpsCenter.Domain.Backup
         |> Ash.Query.filter(database_name == ^db_name)
         |> Ash.Query.sort(started_at: :desc)
         |> Ash.Query.limit(50)
         |> SafeRead.read(actor: user) do
      {:ok, backups} -> backups
      _ -> []
    end
  end

  defp truncate(nil, _), do: "---"

  defp truncate(str, max) when is_binary(str) and byte_size(str) > max, do: String.slice(str, 0, max) <> "..."

  defp truncate(str, _) when is_binary(str), do: str
  defp truncate(_, _), do: "---"

  @engine_labels %{postgresql: "PostgreSQL", mysql: "MySQL", mariadb: "MariaDB", redis: "Redis"}

  defp subtitle(%{engine: :postgresql} = db), do: "PostgreSQL // Owner: #{db.owner || "UNASSIGNED"}"

  defp subtitle(db) do
    host = (db.metadata || %{})["host"]
    "#{@engine_labels[db.engine] || db.engine} // Host: #{host || "unknown"}"
  end

  # Connections, replication and tables query the PostgreSQL cluster; for
  # the host-service engines only the overview (from the monitor's row) applies.
  defp tabs(%{engine: :postgresql}) do
    [
      {"OVERVIEW", :overview},
      {"CONNECTIONS", :connections},
      {"REPLICATION", :replication},
      {"TABLES", :tables},
      {"DATA VAULTS", :backups}
    ]
  end

  defp tabs(_db), do: [{"OVERVIEW", :overview}]

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :engine_labels, @engine_labels)

    ~H"""
    <.page_header title={@database.name} subtitle={subtitle(@database)}>
      <:actions>
        <.status_badge status={@database.status} class="badge-lg" />
      </:actions>
    </.page_header>

    <.tab_nav tabs={tabs(@database)} active_tab={@active_tab} />

    <div :if={@active_tab == :overview}>
      <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
        <.dossier_card title="Datastore Profile" subtitle="core configuration">
          <:field label="Designation">{@database.name}</:field>
          <:field label="Engine">{@engine_labels[@database.engine] || @database.engine}</:field>
          <:field :if={@database.engine != :postgresql} label="Host">
            {(@database.metadata || %{})["host"] || "---"}
          </:field>
          <:field :if={@database.engine in [:mysql, :mariadb]} label="Replication">
            {(@database.metadata || %{})["replication"] || "---"}
          </:field>
          <:field label="Owner">{@database.owner || "---"}</:field>
          <:field label="Status">{@database.status}</:field>
          <:field label="Size">{(@database.size_mb && "#{@database.size_mb} MB") || "---"}</:field>
        </.dossier_card>

        <.dossier_card title="Performance" subtitle="connection & replication metrics">
          <:field label="Connections">{@database.connection_count || "---"}</:field>
          <:field label="Repl. Lag">
            {(@database.replication_lag_seconds && "#{@database.replication_lag_seconds}s") || "---"}
          </:field>
          <:field label="Last Vault">
            {(@database.last_backup_at &&
                Calendar.strftime(@database.last_backup_at, "%Y-%m-%d %H:%M")) || "---"}
          </:field>
        </.dossier_card>
      </div>
    </div>

    <%!-- Connections Tab --%>
    <div :if={@active_tab == :connections}>
      <div :if={@connections == nil || @connections == []}>
        <.empty_state message="No active connections detected" icon_name="hero-link" />
      </div>
      <div :if={@connections != nil && @connections != []} class="overflow-x-auto">
        <table class="table table-xs">
          <thead>
            <tr class="text-primary/70">
              <th class="tracking-wider">PID</th>
              <th class="tracking-wider">USER</th>
              <th class="tracking-wider">CLIENT</th>
              <th class="tracking-wider">STATE</th>
              <th class="tracking-wider">QUERY</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={conn <- @connections} class="hover:bg-base-200/50">
              <td class="font-mono text-xs">{conn["pid"]}</td>
              <td class="text-xs">{conn["usename"] || "---"}</td>
              <td class="font-mono text-xs">{conn["client_addr"] || "local"}</td>
              <td>
                <span class={[
                  "badge badge-xs tracking-wider",
                  conn["state"] == "active" && "badge-success",
                  conn["state"] == "idle" && "badge-ghost",
                  conn["state"] not in ["active", "idle"] && "badge-warning"
                ]}>
                  {conn["state"] || "---"}
                </span>
              </td>
              <td class="font-mono text-xs max-w-xs truncate">{truncate(conn["query"], 80)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>

    <%!-- Replication Tab --%>
    <div :if={@active_tab == :replication}>
      <div :if={@replication == nil || @replication == []}>
        <.empty_state
          message="No replication streams active // This may be normal on replica nodes"
          icon_name="hero-arrows-right-left"
        />
      </div>
      <div :if={@replication != nil && @replication != []} class="overflow-x-auto">
        <table class="table table-xs">
          <thead>
            <tr class="text-primary/70">
              <th class="tracking-wider">CLIENT</th>
              <th class="tracking-wider">STATE</th>
              <th class="tracking-wider">SENT LSN</th>
              <th class="tracking-wider">WRITE LSN</th>
              <th class="tracking-wider">FLUSH LSN</th>
              <th class="tracking-wider">REPLAY LSN</th>
              <th class="tracking-wider">WRITE LAG</th>
              <th class="tracking-wider">REPLAY LAG</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={rep <- @replication} class="hover:bg-base-200/50">
              <td class="font-mono text-xs">{rep["client_addr"] || "---"}</td>
              <td>
                <span class={[
                  "badge badge-xs tracking-wider",
                  rep["state"] == "streaming" && "badge-success",
                  rep["state"] != "streaming" && "badge-warning"
                ]}>
                  {rep["state"] || "---"}
                </span>
              </td>
              <td class="font-mono text-xs">{rep["sent_lsn"] || "---"}</td>
              <td class="font-mono text-xs">{rep["write_lsn"] || "---"}</td>
              <td class="font-mono text-xs">{rep["flush_lsn"] || "---"}</td>
              <td class="font-mono text-xs">{rep["replay_lsn"] || "---"}</td>
              <td class="font-mono text-xs">
                {(rep["write_lag_seconds"] && "#{rep["write_lag_seconds"]}s") || "0s"}
              </td>
              <td class="font-mono text-xs">
                {(rep["replay_lag_seconds"] && "#{rep["replay_lag_seconds"]}s") || "0s"}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>

    <%!-- Tables Tab --%>
    <div :if={@active_tab == :tables}>
      <div :if={@tables == nil || @tables == []}>
        <.empty_state message="No table data available" icon_name="hero-table-cells" />
      </div>
      <div :if={@tables != nil && @tables != []} class="overflow-x-auto">
        <table class="table table-xs">
          <thead>
            <tr class="text-primary/70">
              <th class="tracking-wider">SCHEMA</th>
              <th class="tracking-wider">TABLE</th>
              <th class="tracking-wider text-right">TOTAL SIZE</th>
              <th class="tracking-wider text-right">TABLE SIZE</th>
              <th class="tracking-wider text-right">INDEX SIZE</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={tbl <- @tables} class="hover:bg-base-200/50">
              <td class="text-xs">{tbl["schemaname"]}</td>
              <td class="font-mono text-xs">{tbl["tablename"]}</td>
              <td class="font-mono text-xs text-right">{format_bytes(tbl["total_bytes"])}</td>
              <td class="font-mono text-xs text-right">{format_bytes(tbl["table_bytes"])}</td>
              <td class="font-mono text-xs text-right">{format_bytes(tbl["index_bytes"])}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>

    <%!-- Backups Tab --%>
    <div :if={@active_tab == :backups}>
      <div :if={@backups == nil || @backups == []}>
        <.empty_state message="No vault snapshots recorded" icon_name="hero-archive-box" />
      </div>
      <div :if={@backups != nil && @backups != []} class="overflow-x-auto">
        <table class="table table-xs">
          <thead>
            <tr class="text-primary/70">
              <th class="tracking-wider">TYPE</th>
              <th class="tracking-wider">STATUS</th>
              <th class="tracking-wider">STARTED</th>
              <th class="tracking-wider">COMPLETED</th>
              <th class="tracking-wider text-right">SIZE</th>
              <th class="tracking-wider">ARCHIVE</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={backup <- @backups} class="hover:bg-base-200/50">
              <td class="uppercase text-xs tracking-wider">{backup.backup_type}</td>
              <td><.status_badge status={backup.status} /></td>
              <td class="font-mono text-xs">
                {Calendar.strftime(backup.started_at, "%Y-%m-%d %H:%M")}
              </td>
              <td class="font-mono text-xs">
                {(backup.completed_at &&
                    Calendar.strftime(backup.completed_at, "%Y-%m-%d %H:%M")) || "---"}
              </td>
              <td class="font-mono text-xs text-right">{format_bytes(backup.size_bytes)}</td>
              <td class="font-mono text-xs max-w-xs truncate">
                {backup.tarsnap_archive || "---"}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end
end

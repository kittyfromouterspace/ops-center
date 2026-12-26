defmodule OpsCenterWeb.BackupsLive do
  @moduledoc false
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Helpers, only: [format_bytes: 1]
  import OpsCenterWeb.Live.AuthHelpers, only: [require_infrastructure_access: 1]

  alias OpsCenter.Domain.Backup
  alias OpsCenter.Infrastructure.BackupManager

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        if connected?(socket) do
          OpsCenter.PubSub.Broadcaster.subscribe(:backups)
        end

        {:ok, socket |> assign(:page_title, OpsCenterWeb.Nav.title(:backups)) |> load_backups()}
    end
  end

  @impl true
  def handle_info(_msg, socket) do
    {:noreply, load_backups(socket)}
  end

  @impl true
  def handle_event("trigger-backup", _params, socket) do
    # B-4847: starting a backup runs on the database host — admins only.
    if OpsCenter.Access.admin?(socket.assigns.current_user) do
      Task.start(fn -> BackupManager.trigger_backup() end)
      {:noreply, put_flash(socket, :info, "Backup started on the database host.")}
    else
      {:noreply, put_flash(socket, :error, "Only an admin can start a backup.")}
    end
  end

  def handle_event("refresh-backups", _params, socket) do
    {:noreply, load_backups(socket)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:backups)}
      subtitle="Encrypted database backups, kept with Tarsnap."
    >
      <:actions>
        <%!-- B-5399 --%>
        <.button
          id="backup-run"
          variant="primary"
          size="sm"
          phx-click="trigger-backup"
          confirm="Run a backup of all databases now? It runs on the database host and can take a while."
        >
          <.icon name="hero-arrow-up-tray" class="size-4" /> Run backup
        </.button>
        <button phx-click="refresh-backups" class="btn btn-ghost btn-sm">
          <.icon name="hero-arrow-path" class="size-4" /> Refresh
        </button>
      </:actions>
    </.page_header>

    <div class="stats shadow mb-6 w-full">
      <.stat_card title="Total Vaults" value={@stats.total} icon_name="hero-archive-box" />
      <.stat_card title="Secured" value={@stats.completed} icon_name="hero-check-circle" />
      <.stat_card title="Compromised" value={@stats.failed} icon_name="hero-x-circle" />
      <.stat_card
        title="Vault Size"
        value={format_bytes(@stats.total_size_bytes)}
        icon_name="hero-server-stack"
      />
    </div>

    <div :if={@backups != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
      <.dossier_card
        :for={backup <- @backups}
        title={backup.database_name}
        subtitle={"#{backup.backup_type} // #{format_date(backup.started_at)}"}
        status={backup.status}
      >
        <:field label="Size">{format_bytes(backup.size_bytes)}</:field>
        <:field label="Started">{format_date(backup.started_at)}</:field>
        <:field label="Archive">{backup.tarsnap_archive || "---"}</:field>
        <:field label="Error">{(backup.status == :failed && backup.error_message) || "---"}</:field>
      </.dossier_card>
    </div>

    <.empty_state
      :if={@backups == []}
      message="No vault snapshots found // Execute backup to initialize"
      icon_name="hero-archive-box"
    />

    <div class="cyber-card p-4 mt-6">
      <div class="flex items-start gap-3">
        <.icon name="hero-shield-check" class="size-5 text-info/80 shrink-0 mt-0.5" />
        <div>
          <p class="font-bold text-sm tracking-wider text-info/90 uppercase">Retention Protocol</p>
          <ul class="text-xs list-none mt-2 space-y-1 text-base-content/60 tracking-wider">
            <li class="flex items-center gap-2">
              <span class="w-1 h-1 bg-info/50 rounded-full"></span> Daily snapshots retained 7 cycles
            </li>
            <li class="flex items-center gap-2">
              <span class="w-1 h-1 bg-info/50 rounded-full"></span> Weekly snapshots retained 4 cycles
            </li>
            <li class="flex items-center gap-2">
              <span class="w-1 h-1 bg-info/50 rounded-full"></span>
              Monthly snapshots retained 12 cycles
            </li>
          </ul>
        </div>
      </div>
    </div>
    """
  end

  defp load_backups(socket) do
    backups = Backup.recent!(actor: socket.assigns.current_user)
    stats = BackupManager.get_backup_stats()

    socket
    |> assign(:backups, backups)
    |> assign(:stats, stats)
  end

  defp format_date(datetime) do
    Calendar.strftime(datetime, "%Y-%m-%d %H:%M")
  end
end

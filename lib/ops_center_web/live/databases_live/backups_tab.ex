defmodule OpsCenterWeb.DatabasesLive.BackupsTab do
  @moduledoc """
  The Backups tab of Databases (B-5397; was `/backups`, BackupsLive): recent
  backups across the fleet, their totals and the retention rule. Each
  database's own page keeps its backups tab.
  """
  use OpsCenterWeb, :html

  import OpsCenterWeb.Helpers, only: [format_bytes: 1]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias OpsCenter.Domain.Backup
  alias OpsCenter.Infrastructure.BackupManager

  @doc "Assigns `:backups` and `:backup_stats`."
  def load(socket) do
    socket
    |> assign(:backups, Backup.recent!(actor: socket.assigns.current_user))
    |> assign(:backup_stats, BackupManager.get_backup_stats())
  end

  @doc "Handles the tab's events."
  def handle_event("trigger-backup", _params, socket) do
    # B-4847: starting a backup runs on the database host — admins only.
    if OpsCenter.Access.admin?(socket.assigns.current_user) do
      Task.start(fn -> BackupManager.trigger_backup() end)
      put_flash(socket, :info, "Backup started on the database host.")
    else
      put_flash(socket, :error, "Only an admin can start a backup.")
    end
  end

  def handle_event("refresh-backups", _params, socket), do: load(socket)

  attr :backups, :list, required: true
  attr :can_run, :boolean, default: false, doc: "an admin: may start a backup (B-5398)"
  attr :stats, :map, required: true

  def tab(assigns) do
    ~H"""
    <div class="flex justify-end gap-2 mb-4">
      <.button
        :if={@can_run}
        id="backup-run"
        variant="primary"
        size="sm"
        phx-click="trigger-backup"
        confirm="Run a backup of all databases now? It runs on the database host and can take a while."
      >
        <.icon name="hero-arrow-up-tray" class="size-4" /> Run backup
      </.button>
      <.button phx-click="refresh-backups" variant="ghost" size="sm">
        <.icon name="hero-arrow-path" class="size-4" /> Refresh
      </.button>
    </div>

    <div class="stats shadow mb-6 w-full">
      <.stat_card title="Backups" value={@stats.total} icon_name="hero-archive-box" />
      <.stat_card title="Completed" value={@stats.completed} icon_name="hero-check-circle" />
      <.stat_card title="Failed" value={@stats.failed} icon_name="hero-x-circle" />
      <.stat_card
        title="Total size"
        value={format_bytes(@stats.total_size_bytes)}
        icon_name="hero-server-stack"
      />
    </div>

    <div :if={@backups != []} class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-4">
      <.dossier_card
        :for={backup <- @backups}
        title={backup.database_name}
        subtitle={OpsCenterWeb.Labels.status(backup.backup_type)}
        status={backup.status}
      >
        <:field label="Size">{format_bytes(backup.size_bytes)}</:field>
        <:field label="Started"><.time at={backup.started_at} /></:field>
        <:field label="Archive">{backup.tarsnap_archive || "—"}</:field>
        <:field label="Error">{(backup.status == :failed && backup.error_message) || "—"}</:field>
      </.dossier_card>
    </div>

    <.empty_state
      :if={@backups == []}
      message={if @can_run, do: "No backups yet. Start one with Run backup.", else: "No backups yet."}
      icon_name="hero-archive-box"
    />

    <div class="cyber-card p-4 mt-6">
      <div class="flex items-start gap-3">
        <.icon name="hero-shield-check" class="size-5 text-info/80 shrink-0 mt-0.5" />
        <div>
          <p class="font-bold text-sm text-info/90">Retention</p>
          <ul class="text-sm list-disc ml-4 mt-2 space-y-1 text-base-content/70">
            <li>Daily backups are kept for 7 days.</li>
            <li>Weekly backups are kept for 4 weeks.</li>
            <li>Monthly backups are kept for 12 months.</li>
          </ul>
        </div>
      </div>
    </div>
    """
  end
end

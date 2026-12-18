defmodule OpsCenter.Infrastructure.BackupManager do
  @moduledoc """
  Manages database backups by delegating to the db-backup script running
  on the database host. Backups run directly on the host via systemd timer
  (daily at 2 AM UTC). This module provides:

  - Manual backup triggers via SSH
  - Status reading from the host's last-backup.json
  - Backup record tracking in the OpsCenter database
  - Listing local backup files on the host
  """

  alias OpsCenter.Domain.Backup
  alias OpsCenter.Infrastructure.FirecrackerManager, as: FC
  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @status_file "/var/backups/postgres/last-backup.json"

  @doc """
  Trigger an immediate backup on the database host.
  Creates a backup record and runs the db-backup script via SSH.
  """
  def trigger_backup do
    host = FC.default_host()

    with {:ok, backup} <- create_backup_record(),
         {:ok, _output} <- ssh_cmd(host, "db-backup"),
         {:ok, status} <- read_host_status(host) do
      complete_backup_from_status(backup, status)
      broadcast_backup_event(:completed, backup)
      {:ok, backup}
    else
      {:error, reason} = error ->
        Logger.error("Backup trigger failed: #{inspect(reason)}")
        broadcast_backup_event(:failed, %{reason: reason})
        error
    end
  end

  @doc """
  Read the latest backup status from the database host.
  Returns the parsed JSON from /var/backups/postgres/last-backup.json.
  """
  def get_host_status do
    host = FC.default_host()
    read_host_status(host)
  end

  @doc """
  List backup files on the database host.
  Returns a list of %{filename, size_bytes, modified_at} maps.
  """
  def list_host_backups do
    host = FC.default_host()

    case ssh_cmd(host, "ls -la --time-style=full-iso /var/backups/postgres/*.sql.gz 2>/dev/null") do
      {:ok, output} ->
        files =
          output
          |> String.split("\n", trim: true)
          |> Enum.map(&parse_ls_line/1)
          |> Enum.reject(&is_nil/1)

        {:ok, files}

      {:error, _} ->
        {:ok, []}
    end
  end

  def list_backups(_opts \\ []) do
    Backup.recent!(authorize?: false)
  end

  def get_backup_stats do
    backups = Backup.list!(authorize?: false)

    %{
      total: length(backups),
      completed: Enum.count(backups, &(&1.status == :completed)),
      failed: Enum.count(backups, &(&1.status == :failed)),
      pending: Enum.count(backups, &(&1.status == :pending)),
      in_progress: Enum.count(backups, &(&1.status == :in_progress)),
      total_size_bytes: calculate_total_size(backups)
    }
  end

  # --- Private ---

  defp create_backup_record do
    %{
      database_name: "all",
      backup_type: :full,
      status: :in_progress,
      started_at: DateTime.utc_now()
    }
    |> Backup.create!()
    |> then(&{:ok, &1})
  rescue
    e -> {:error, {:failed_to_create_record, Exception.message(e)}}
  end

  defp complete_backup_from_status(backup, status) do
    size = Map.get(status, "local_size_bytes", 0)
    archive = "host-backup-#{Map.get(status, "timestamp", "unknown")}"

    Backup.mark_completed!(backup, %{
      size_bytes: size,
      tarsnap_archive: archive
    })
  rescue
    e ->
      Logger.warning("Failed to update backup record: #{Exception.message(e)}")
  end

  defp read_host_status(host) do
    case ssh_cmd(host, "cat #{@status_file}") do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, status} -> {:ok, status}
          {:error, _} -> {:error, :invalid_status_json}
        end

      {:error, reason} ->
        {:error, {:status_read_failed, reason}}
    end
  end

  defp parse_ls_line(line) do
    # Parse: -rw------- 1 root root 12345 2026-03-22 02:00:05.000000000 +0000 filename.sql.gz
    case Regex.run(
           ~r/\S+\s+\S+\s+\S+\s+\S+\s+(\d+)\s+(\d{4}-\d{2}-\d{2})\s+(\S+)\s+\S+\s+(.+)$/,
           line
         ) do
      [_, size, date, time, filename] ->
        %{
          filename: Path.basename(filename),
          size_bytes: String.to_integer(size),
          modified_at: "#{date}T#{time}Z"
        }

      _ ->
        nil
    end
  end

  defp calculate_total_size(backups) do
    backups
    |> Enum.filter(&(&1.status == :completed))
    |> Enum.reduce(0, fn backup, acc -> acc + (backup.size_bytes || 0) end)
  end

  defp broadcast_backup_event(event, data) do
    Broadcaster.broadcast(:backups, %{
      event: event,
      data: data,
      timestamp: DateTime.utc_now()
    })
  end

  defp ssh_cmd(host, cmd) do
    ssh_key = FC.host_ssh_key()
    ssh_user = FC.host_ssh_user()
    executable = System.find_executable("ssh")

    if executable do
      args = [
        "-i",
        ssh_key,
        "-o",
        "ConnectTimeout=30",
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=no",
        "-o",
        "UserKnownHostsFile=/dev/null",
        "#{ssh_user}@#{host}",
        cmd
      ]

      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: args
        ])

      collect_output(port, [])
    else
      {:error, {:command_not_found, "ssh not found in PATH"}}
    end
  end

  defp collect_output(port, acc) do
    receive do
      {^port, {:data, data}} ->
        collect_output(port, [data | acc])

      {^port, {:exit_status, 0}} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()}

      {^port, {:exit_status, code}} ->
        {:error, {:exit_code, code, acc |> Enum.reverse() |> IO.iodata_to_binary()}}
    after
      300_000 ->
        Port.close(port)
        {:error, :timeout}
    end
  end
end

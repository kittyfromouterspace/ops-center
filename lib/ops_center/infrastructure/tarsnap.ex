defmodule OpsCenter.Infrastructure.Tarsnap do
  @moduledoc """
  Client for Tarsnap backup service.
  Handles archive creation, listing, and deletion with retention management.
  """

  require Logger

  @default_retention %{
    daily: 7,
    weekly: 4,
    monthly: 12
  }

  def create_archive(archive_name, path, opts \\ []) do
    compression = Keyword.get(opts, :compression, :zstd)
    compression_flag = compression_flag(compression)

    args = List.flatten(["--create", compression_flag, "--archive-name", archive_name, path])

    case run_tarsnap(args) do
      {:ok, output} ->
        {:ok, %{archive_name: archive_name, output: output}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def list_archives(opts \\ []) do
    args = ["--list-archives"]

    args =
      if prefix = Keyword.get(opts, :prefix) do
        args ++ ["--archive-names", "#{prefix}*"]
      else
        args
      end

    case run_tarsnap(args) do
      {:ok, output} ->
        archives =
          output
          |> String.split("\n", trim: true)
          |> Enum.map(&parse_archive_info/1)

        {:ok, archives}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def get_archive_stats(archive_name) do
    args = ["--print-stats", "--archive-name", archive_name]

    case run_tarsnap(args) do
      {:ok, output} ->
        {:ok, parse_stats(output)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def delete_archive(archive_name) do
    args = ["--delete", "--archive-name", archive_name]

    case run_tarsnap(args) do
      {:ok, output} ->
        {:ok, output}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def prune_archives(prefix, opts \\ []) do
    retention = Keyword.get(opts, :retention, @default_retention)

    case list_archives(prefix: prefix) do
      {:ok, archives} ->
        to_delete = compute_archives_to_prune(archives, retention)

        Logger.info("Pruning #{length(to_delete)} archives for prefix: #{prefix}")

        Enum.each(to_delete, fn archive ->
          Logger.info("Deleting archive: #{archive.name}")
          delete_archive(archive.name)
        end)

        {:ok, %{deleted: length(to_delete), kept: length(archives) - length(to_delete)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def archive_exists?(archive_name) do
    case list_archives() do
      {:ok, archives} ->
        Enum.any?(archives, fn archive -> archive.name == archive_name end)

      {:error, _} ->
        false
    end
  end

  defp compute_archives_to_prune(archives, retention) do
    now = DateTime.utc_now()

    daily_cutoff = DateTime.shift(now, day: -retention.daily)
    weekly_cutoff = DateTime.shift(now, week: -retention.weekly)
    monthly_cutoff = DateTime.shift(now, day: -retention.monthly * 30)

    {daily, rest} = Enum.split_with(archives, &is_daily?(&1, daily_cutoff))
    {weekly, rest} = Enum.split_with(rest, &is_weekly?(&1, weekly_cutoff))
    {monthly, _rest} = Enum.split_with(rest, &is_monthly?(&1, monthly_cutoff))

    to_keep = daily ++ weekly ++ monthly
    Enum.reject(archives, fn a -> a in to_keep end)
  end

  defp is_daily?(archive, cutoff) do
    case archive.timestamp do
      nil -> false
      ts -> DateTime.after?(ts, cutoff)
    end
  end

  defp is_weekly?(archive, cutoff) do
    case archive.timestamp do
      nil ->
        false

      ts ->
        DateTime.after?(ts, cutoff) and
          is_weekly_backup?(ts)
    end
  end

  defp is_monthly?(archive, cutoff) do
    case archive.timestamp do
      nil ->
        false

      ts ->
        DateTime.after?(ts, cutoff) and
          is_monthly_backup?(ts)
    end
  end

  defp is_weekly_backup?(datetime) do
    datetime.day <= 7
  end

  defp is_monthly_backup?(datetime) do
    datetime.day == 1
  end

  defp parse_archive_info(name) do
    %{
      name: name,
      timestamp: extract_timestamp_from_name(name)
    }
  end

  defp extract_timestamp_from_name(name) do
    case Regex.run(~r/(\d{4}-\d{2}-\d{2})/, name) do
      [_, date_str] ->
        case Date.from_iso8601(date_str) do
          {:ok, date} -> DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp parse_stats(output) do
    %{
      raw: output,
      total_size: extract_size(output, "Total size"),
      compressed_size: extract_size(output, "Compressed size")
    }
  end

  defp extract_size(output, label) do
    case Regex.run(~r/#{label}:\s+(\d+)/, output) do
      [_, size] -> String.to_integer(size)
      _ -> nil
    end
  end

  defp compression_flag(:zstd), do: "--zstd"
  defp compression_flag(:lzma), do: "--lzma"
  defp compression_flag(:bzip2), do: "--bzip2"
  defp compression_flag(:gzip), do: "--gzip"
  defp compression_flag(:none), do: "--no-compression"
  defp compression_flag(_), do: "--zstd"

  defp run_tarsnap(args) do
    config = Application.get_env(:ops_center, __MODULE__, [])
    tarsnap_path = Keyword.get(config, :tarsnap_path, "tarsnap")

    env = build_tarsnap_env(config)

    case System.cmd(tarsnap_path, args, env: env, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, exit_code} -> {:error, {exit_code, output}}
    end
  rescue
    e in ErlangError ->
      {:error, {:command_not_found, Exception.message(e)}}
  end

  defp build_tarsnap_env(config) do
    base_env = %{
      "TARSNAP_CACHE" => Keyword.get(config, :cache_dir, "/tmp/tarsnap-cache"),
      "TARSNAP_KEYFILE" => Keyword.get(config, :keyfile, "/app/secrets/tarsnap.key")
    }

    if config_file = Keyword.get(config, :config_file) do
      Map.put(base_env, "TARSNAP_CONFIG", config_file)
    else
      base_env
    end
  end
end

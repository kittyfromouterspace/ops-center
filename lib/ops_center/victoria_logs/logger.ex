defmodule OpsCenter.VictoriaLogs.Logger do
  @moduledoc """
  Erlang `:logger_handler` that ships application logs to VictoriaLogs via LogShipper.

  Captures info-level and above logs, enriches them with metadata (module,
  request_id), and forwards to the batching LogShipper.

  ## Configuration

      config :ops_center, OpsCenter.VictoriaLogs.Logger,
        level: :info

      config :logger, [
        {:handler, :victoria_logger, OpsCenter.VictoriaLogs.Logger, %{}}
      ]
  """

  @behaviour :logger_handler

  @impl :logger_handler
  def log(event, _config) do
    # Recursion guard: prevent re-entrant shipping when Client logs warnings
    if Process.get(:victoria_logs_shipping) do
      :ok
    else
      Process.put(:victoria_logs_shipping, true)

      try do
        app_config = Application.get_env(:ops_center, __MODULE__, [])
        min_level = Keyword.get(app_config, :level, :info)

        if level_enabled?(event.level, min_level) do
          entry = build_entry(event)
          OpsCenter.VictoriaLogs.LogShipper.ship(entry)
        end
      after
        Process.delete(:victoria_logs_shipping)
      end

      :ok
    end
  end

  @doc false
  # Public for tests (B-5166).
  def build_entry(event) do
    meta = event.meta

    # B-313/B-316 canonical fields: `source` distinguishes the in-app handler
    # from the fusebox serial/migrate paths; `component` partitions a deploy's
    # stages (reconciler/webhook/app); `artifact_hash` is the deploy correlation
    # key. The reconciler/webhook set `component`/`artifact_hash` per-line via
    # Logger.metadata; everything else defaults to "app".
    entry =
      maybe_put(
        %{
          "_msg" => extract_message(event.msg),
          "_time" => format_timestamp(meta[:time]),
          "level" => to_string(event.level),
          "service" => "ops_center",
          "source" => "app",
          "component" => component(meta),
          "host" => hostname()
        },
        "artifact_hash",
        artifact_hash(meta)
      )

    entry =
      if mfa = meta[:mfa] do
        Map.put(entry, "module", format_mfa(mfa))
      else
        entry
      end

    entry
    |> maybe_put("request_id", meta[:request_id])
    # B-21: a cron run's line is queryable as `component:cron project:<slug> cron:<name>`.
    |> maybe_put("project", string_or_nil(meta[:project]))
    |> maybe_put("cron", string_or_nil(meta[:cron]))
    |> maybe_put("cron_status", string_or_nil(meta[:cron_status]))
  end

  defp string_or_nil(nil), do: nil
  defp string_or_nil(v) when is_binary(v), do: v
  defp string_or_nil(v) when is_atom(v), do: Atom.to_string(v)
  defp string_or_nil(_), do: nil

  defp component(meta) do
    case meta[:component] do
      nil -> "app"
      c -> to_string(c)
    end
  end

  # Deploy correlation key (B-313): an explicit per-line override wins, then the
  # VM's own ARTIFACT_HASH env, then derive it from RELEASE_NODE (`<slug>_<hash>@ip`).
  # Normalised to the fleet-standard 12-char short hash so the app-side key
  # cross-matches the fusebox/serial/migrate side in a single `artifact_hash:<12>`
  # query.
  defp artifact_hash(meta) do
    raw =
      nilify(meta[:artifact_hash]) ||
        nilify(System.get_env("ARTIFACT_HASH")) ||
        hash_from_release_node()

    case raw do
      h when is_binary(h) -> String.slice(h, 0, 12)
      _ -> nil
    end
  end

  defp hash_from_release_node do
    case System.get_env("RELEASE_NODE") do
      node when is_binary(node) ->
        case Regex.run(~r/_([0-9a-f]{12})@/, node) do
          [_, hash] -> hash
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp nilify(""), do: nil
  defp nilify(v), do: v

  defp extract_message({:string, msg}), do: IO.chardata_to_string(msg)

  # B-5166: Elixir's translator keeps the RAW report and adds its text as
  # :elixir_translation. Ship the text: inspecting the report shipped the
  # crashed process's whole state. Anything else is redacted (the primary
  # filter already ran; this guards a handler reached some other way).
  defp extract_message({:report, %{elixir_translation: text}}), do: IO.chardata_to_string(text)

  defp extract_message({:report, [{:elixir_translation, text} | _]}), do: IO.chardata_to_string(text)

  defp extract_message({:report, msg}), do: inspect(OpsCenter.Redact.redact(msg))
  defp extract_message(msg), do: inspect(OpsCenter.Redact.redact(msg))

  defp format_timestamp(nil), do: DateTime.to_iso8601(DateTime.utc_now())

  defp format_timestamp(timestamp) when is_integer(timestamp) do
    timestamp
    |> DateTime.from_unix!(:microsecond)
    |> DateTime.to_iso8601()
  end

  defp format_timestamp(_), do: DateTime.to_iso8601(DateTime.utc_now())

  defp format_mfa({mod, fun, arity}), do: "#{inspect(mod)}.#{fun}/#{arity}"
  defp format_mfa(_), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, to_string(value))

  defp hostname do
    case :net_kernel.nodename() do
      :ignored -> system_hostname()
      :nonode@nohost -> system_hostname()
      node -> node |> to_string() |> String.split("@") |> List.last()
    end
  end

  defp system_hostname do
    {:ok, name} = :inet.gethostname()
    to_string(name)
  end

  @levels [:emergency, :alert, :critical, :error, :warning, :notice, :info, :debug]

  defp level_enabled?(level, min_level) do
    level_idx = Enum.find_index(@levels, &(&1 == level)) || 999
    min_idx = Enum.find_index(@levels, &(&1 == min_level)) || 999
    level_idx <= min_idx
  end
end

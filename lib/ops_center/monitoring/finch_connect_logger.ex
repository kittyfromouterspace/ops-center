defmodule OpsCenter.Monitoring.FinchConnectLogger do
  @moduledoc """
  B-2839: names every FAILED Finch connect at warning.

  The `transport_error_class` log rule counts ops_center's own
  `** (Req.TransportError) connection refused` banners, but Req's retry step
  (`Req.Steps.log_retry/5`) logs them WITHOUT the URL — a day of swap-window
  burst forensics could not name the dialing client from the logs alone.
  Finch's `:connect` telemetry carries the full endpoint
  (`scheme://host:port`) plus the wrapped error, and its `:stop` event fires
  on failed connects with `meta[:error]` set; this handler mirrors failed
  connects (only) into the same log stream, so the next swap-window burst
  names its target and the dialing client can be fixed or quietened
  deliberately. Also mirrors `[:finch, :request, :exception]`, which names
  the full request when a raised exception escapes a call.

  Attach from Application start; off with
  `config :ops_center, :finch_connect_failure_logger, false`.
  """

  require Logger

  @handler_id "b2839-finch-connect-failure-logger"
  @events [
    [:finch, :connect, :stop],
    [:finch, :request, :exception],
    # The :request/:stop event carries meta.result — {:error, wrapped, _} for
    # every refused/failed request WITH the full Finch.Request (method + URL).
    # Req's retry step logs the same failures WITHOUT the URL, which is why
    # the banner dialer stayed anonymous for a full day of forensics.
    [:finch, :request, :stop]
  ]

  def attach do
    if enabled?() do
      :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, :no_state)
    end

    :ok
  end

  def detach do
    :telemetry.detach(@handler_id)
  end

  defp enabled?, do: :ops_center |> Application.get_env(__MODULE__, []) |> Keyword.get(:enabled, true)

  # NOT @impl: :telemetry handler functions are attached, not behaviour-
  # dispatched — @impl with no behaviour fails warnings-as-errors (the B-2839
  # session's WIP swept into main via the B-2828 push, then fixed here).
  def handle_event([:finch, :connect, :stop], _measure, meta, _state) do
    case meta[:error] do
      nil ->
        :ok

      error ->
        Logger.warning(
          "FinchConnectLogger: connect FAILED #{meta[:scheme]}://#{meta[:host]}:#{meta[:port]} — " <>
            "#{inspect(error, limit: 8)}"
        )
    end

    :ok
  rescue
    _ -> :ok
  end

  def handle_event([:finch, :request, :exception], _measure, meta, _state) do
    req = meta[:request] || %{}

    Logger.warning(
      "FinchConnectLogger: request EXCEPTION #{Map.get(req, :method)} " <>
        "#{Map.get(req, :scheme)}://#{Map.get(req, :host)}:#{Map.get(req, :port)}#{Map.get(req, :path)}" <>
        " — #{inspect(meta[:reason], limit: 8)}"
    )

    :ok
  rescue
    _ -> :ok
  end

  def handle_event([:finch, :request, :stop], _measure, meta, _state) do
    case meta[:result] do
      {:error, error, _acc} ->
        req = meta[:request] || %{}

        Logger.warning(
          "FinchConnectLogger: request FAILED #{Map.get(req, :method)} " <>
            "#{Map.get(req, :scheme)}://#{Map.get(req, :host)}:#{Map.get(req, :port)}#{Map.get(req, :path)}" <>
            " — #{inspect(error, limit: 8)}"
        )

      _ ->
        :ok
    end

    :ok
  rescue
    _ -> :ok
  end

  def handle_event(_event, _measure, _meta, _state), do: :ok
end

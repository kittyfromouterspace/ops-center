defmodule OpsCenterWeb.Plugs.RecordMcpToolCall do
  @moduledoc """
  Records one `McpToolCall` row per MCP `tools/call` request (B-800).

  ## Why a plug and not telemetry

  There is no telemetry to attach to: `ash_ai` 0.7.2 emits no events from
  `AshAi.Mcp.Server` or `AshAi.Tool.Execution`. Wrapping the forward is the
  only place in our own code that sees both the request and the response.
  (Contributing the events upstream would be the better long-term shape; this
  does not preclude it.)

  ## How the outcome is determined

  JSON-RPC signals tool failure with `"isError": true` **inside an HTTP 200**,
  which is exactly why the request log was useless here. `resp_body` is scanned
  for that token — a byte match, not a decode, because this runs on every call
  and the common case is success. Only when the token IS present do we decode,
  to pull the message out and bucket it. Cheap path common, expensive path rare.

  ## Best-effort, always

  Every failure mode here — unparseable body, a decode error, the database
  being unavailable — must leave the tool call itself untouched. The recording
  runs in a detached task after the response has been sent, and any error is
  logged and swallowed. An audit table is never worth failing a request for.
  """

  @behaviour Plug

  alias OpsCenter.Domain.McpToolCall

  require Logger

  # Enough of the message to see WHICH argument was wrong, without storing an
  # unbounded server-generated string.
  @error_message_limit 500

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case tool_call_details(conn) do
      nil ->
        conn

      {tool_name, argument_keys} ->
        started_at = System.monotonic_time(:millisecond)

        Plug.Conn.register_before_send(conn, fn sent_conn ->
          record(
            sent_conn,
            tool_name,
            argument_keys,
            System.monotonic_time(:millisecond) - started_at
          )

          sent_conn
        end)
    end
  end

  # Only `tools/call` is interesting. `tools/list`, `initialize` and the rest
  # are protocol chatter and would drown the signal.
  defp tool_call_details(%Plug.Conn{body_params: %{"method" => "tools/call", "params" => params}}) when is_map(params) do
    case params["name"] do
      name when is_binary(name) -> {name, argument_keys(params["arguments"])}
      _ -> nil
    end
  end

  defp tool_call_details(_conn), do: nil

  # Argument SHAPE only — key names, never values. Nested one level so
  # AshAi's `input`-wrapped arguments are visible as `input.number` rather than
  # collapsing to a single uninformative `input`.
  defp argument_keys(args) when is_map(args) do
    args
    |> Enum.flat_map(fn
      {key, value} when is_map(value) -> Enum.map(Map.keys(value), &"#{key}.#{&1}")
      {key, _value} -> [key]
    end)
    |> Enum.sort()
  end

  defp argument_keys(_), do: []

  defp record(conn, tool_name, argument_keys, duration_ms) do
    body = conn.resp_body || ""
    {outcome, error_class, error_message} = classify(body)
    actor = conn.assigns[:current_user]

    attrs = %{
      tool_name: tool_name,
      actor_id: actor && Map.get(actor, :id),
      actor_email: actor && actor_email(actor),
      outcome: outcome,
      error_class: error_class,
      error_message: error_message,
      duration_ms: duration_ms,
      result_bytes: byte_size(body),
      argument_keys: argument_keys,
      called_at: DateTime.utc_now()
    }

    Task.Supervisor.start_child(OpsCenter.TaskSupervisor, fn ->
      try do
        # authz: audit write on the request path; the tool call itself is authorized by its action
        case McpToolCall.record(tool_name, attrs, authorize?: false) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("RecordMcpToolCall: not recorded: #{inspect(reason)}")
        end
      rescue
        error -> Logger.warning("RecordMcpToolCall: not recorded: #{inspect(error)}")
      catch
        # A checkout failure against a dead pool EXITs rather than raising. An
        # audit row is never worth a crash report, in prod or in a test whose
        # sandbox has already gone away.
        kind, reason ->
          Logger.warning("RecordMcpToolCall: not recorded: #{inspect({kind, reason})}")
      end
    end)

    :ok
  rescue
    error ->
      Logger.warning("RecordMcpToolCall: not recorded: #{inspect(error)}")
      :ok
  end

  # A failed call comes back in one of TWO shapes, and both are HTTP 200:
  #
  #   1. tool-level  — {"result": {"isError": true, "content": [...]}}
  #   2. protocol    — {"error": {"code": -32602, "message": "..."}}
  #
  # The second is easy to miss. A PERMISSION failure lands there, and reads
  # `Tool not found: create_backlog_item` — ash_ai resolves the tool against
  # what the actor may use, so a non-admin key calling an admin tool is told the
  # tool does not exist. Recording it faithfully is the point: a spike of
  # not_found on a tool that plainly exists is a permissions problem wearing a
  # misleading message, and until now nothing could see it happening.
  #
  # The byte match is the cheap common path; we decode only once we know the
  # call failed.
  defp classify(body) do
    if :binary.match(body, "\"isError\":true") == :nomatch and
         :binary.match(body, "\"error\":{") == :nomatch do
      {:ok, nil, nil}
    else
      message = error_message(body)
      {:error, error_class(message), message}
    end
  end

  defp error_message(body) do
    case Jason.decode(body) do
      {:ok, %{"result" => %{"content" => content}}} when is_list(content) ->
        content |> Enum.map_join(" ", &(&1["text"] || "")) |> truncate()

      {:ok, %{"error" => %{"message" => message}}} when is_binary(message) ->
        truncate(message)

      _ ->
        nil
    end
  end

  defp truncate(message), do: String.slice(message, 0, @error_message_limit)

  defp error_class(nil), do: :unknown

  defp error_class(message) do
    downcased = String.downcase(message)

    cond do
      String.contains?(downcased, ["forbidden", "not authorized", "unauthorized"]) ->
        :forbidden

      String.contains?(downcased, ["not found", "no such"]) ->
        :not_found

      String.contains?(downcased, ["is required", "invalid", "must be", "could not parse"]) ->
        :invalid_argument

      true ->
        :unknown
    end
  end

  defp actor_email(actor) do
    case Map.get(actor, :email) do
      nil -> nil
      email -> to_string(email)
    end
  end
end

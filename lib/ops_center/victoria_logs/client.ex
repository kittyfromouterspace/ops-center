defmodule OpsCenter.VictoriaLogs.Client do
  @moduledoc """
  HTTP client for querying and ingesting logs into VictoriaLogs.

  Uses Req for HTTP requests. Connects to the local VictoriaLogs instance
  configured via application config or `VICTORIALOGS_URL` environment variable.
  """

  require Logger

  @default_url "http://127.0.0.1:9428"
  @stream_fields "service,host"

  # B-3079: every host runs VictoriaLogs as TWO listeners. `:9428` is an
  # insert-only frontend (select disabled) — the address every guest, fusebox
  # and this app ship to, unauthenticated. `:9429` is the store itself, behind
  # HTTP basic auth: the select API lives only there, and only ops_center holds
  # the password (`VICTORIALOGS_SELECT_PASSWORD`). Before this, any tenant VM
  # could read every project's and every host's logs off `:9428`.
  @ingest_port 9428
  @select_user "ops_center"

  def base_url do
    config = Application.get_env(:ops_center, __MODULE__, [])
    Keyword.get(config, :url, @default_url)
  end

  @doc """
  Returns configured remote VictoriaLogs endpoints as `[{name, url}]`.
  """
  def remote_endpoints do
    config = Application.get_env(:ops_center, __MODULE__, [])
    Keyword.get(config, :remote_endpoints, [])
  end

  @doc """
  B-1613: the other ops_center hosts' VictoriaLogs endpoints — queried over
  HTTP only when their peer ops_center node is not connected.
  """
  def peer_endpoints do
    config = Application.get_env(:ops_center, __MODULE__, [])
    Keyword.get(config, :peer_endpoints, [])
  end

  @doc """
  B-1613 (pure): the HTTP fallbacks a fan-out needs. Each peer host is normally
  served by its ops_center node over erpc; when fewer peer nodes are connected
  than there are peer hosts, we cannot tell WHICH host is missing (a node name
  carries an overlay IP, not a server), so every peer host is queried over HTTP
  — duplicates collapse in the merge. Returns `{fallback_endpoints, errors}`;
  the error makes the gap visible instead of silent.
  """
  @spec peer_fallback([node()], [{String.t(), String.t()}]) ::
          {[{String.t(), String.t()}], [{atom(), String.t()}]}
  def peer_fallback(connected_peer_nodes, peers) do
    missing = length(peers) - length(connected_peer_nodes)

    if missing > 0 do
      {peers,
       [
         {:peer_nodes_unconnected,
          "#{missing} peer ops_center node(s) not connected; queried " <>
            Enum.map_join(peers, ", ", &elem(&1, 0)) <> " over HTTP instead"}
       ]}
    else
      {[], []}
    end
  end

  @doc """
  Ingest a batch of log entries via JSON lines protocol.
  Each entry should be a map with at least `_msg` and `level` fields.
  """
  def ingest(entries) when is_list(entries) do
    body = Enum.map_join(entries, "\n", &Jason.encode!/1)
    url = "#{base_url()}/insert/jsonline?_stream_fields=#{@stream_fields}"

    case Req.post(url,
           body: body,
           headers: [{"content-type", "application/stream+json"}],
           receive_timeout: 5_000
         ) do
      {:ok, %{status: status}} when status in 200..299 ->
        # Clear the connection warning flag on success
        if persistent_term_get(:victorialogs_conn_warned, false) do
          Logger.info("VictoriaLogs connection restored")
          :persistent_term.put(:victorialogs_conn_warned, false)
        end

        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning("VictoriaLogs ingest failed: HTTP #{status} - #{inspect(body)}")
        {:error, {:http, status, body}}

      {:error, reason} ->
        # Only log connection errors once, then suppress to avoid log spam
        log_ingest_error(reason)
        {:error, reason}
    end
  end

  # Track whether we've already logged a connection error to suppress spam.
  # Uses a persistent_term as a simple flag — no GenServer needed.
  defp log_ingest_error(%Req.TransportError{reason: :econnrefused}) do
    if !persistent_term_get(:victorialogs_conn_warned, false) do
      Logger.warning("VictoriaLogs unreachable (connection refused) — suppressing further warnings")

      :persistent_term.put(:victorialogs_conn_warned, true)
    end
  end

  defp log_ingest_error(reason) do
    Logger.warning("VictoriaLogs ingest error: #{inspect(reason)}")
  end

  defp persistent_term_get(key, default) do
    :persistent_term.get(key)
  rescue
    ArgumentError -> default
  end

  @doc """
  B-1740: the VictoriaLogs instance of ONE fleet host — its fc-bridge listener
  (`http://172.20.N.1:9428`), reachable over the mesh from every host
  and VM. Each host's instance holds exactly that host's logs: its syslog
  (every unit, via rsyslog) and its VMs' app logs. `nil` for a name that is
  not `serverN`.
  """
  @spec server_url(String.t()) :: String.t() | nil
  def server_url(server) when is_binary(server) do
    case OpsCenter.Topology.fc_bridge_ip(server) do
      nil -> nil
      ip -> "http://#{ip}:9428"
    end
  rescue
    _ -> nil
  end

  def server_url(_), do: nil

  @doc """
  Query one host's VictoriaLogs (see `server_url/1`). Same options and entry
  shape as `query/2`. `{:error, :unknown_server}` for a non-fleet name.
  """
  @spec query_server(String.t(), String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def query_server(server, query_string, opts \\ []) do
    case server_url(server) do
      nil -> {:error, :unknown_server}
      url -> query_remote(url, query_string, opts)
    end
  end

  @doc """
  Query logs using LogsQL.

  Options:
    - `:start` - time range start (e.g., "5m", "1h", ISO8601)
    - `:end` - time range end
    - `:limit` - max results (default 100)
  """
  def query(query_string, opts \\ []) do
    start = Keyword.get(opts, :start, "1h")
    limit = Keyword.get(opts, :limit, 100)

    params =
      URI.encode_query(%{
        "query" => query_string,
        "start" => start,
        "limit" => limit
      })

    end_param = Keyword.get(opts, :end)
    params = if end_param, do: params <> "&end=#{URI.encode(end_param)}", else: params

    case select_get(base_url(), "/select/logsql/query?#{params}",
           headers: [{"accept", "application/stream+json"}],
           receive_timeout: 5_000,
           decode_body: false
         ) do
      {:ok, %{status: 200, body: body}} ->
        entries =
          body
          |> String.split("\n", trim: true)
          |> Enum.map(&Jason.decode!/1)
          |> Enum.map(&normalize_entry/1)

        {:ok, entries}

      {:ok, %{status: status, body: body}} ->
        {:error, {:http, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Get log hit counts over time for histogram display.

  Options:
    - `:start` - time range start
    - `:end` - time range end
    - `:step` - bucket step (e.g., "5m", "1h")
  """
  def hits(query_string, opts \\ []) do
    start = Keyword.get(opts, :start, "1h")
    step = Keyword.get(opts, :step, "5m")

    params = URI.encode_query(%{"query" => query_string, "start" => start, "step" => step})

    end_param = Keyword.get(opts, :end)
    params = if end_param, do: params <> "&end=#{URI.encode(end_param)}", else: params

    case select_get(base_url(), "/select/logsql/hits?#{params}", receive_timeout: 10_000) do
      {:ok, %{status: 200, body: body}} ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error, {:http, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Query logs from all cluster nodes and remote endpoints, merging and sorting results.
  """
  def query_cluster(query_string, opts \\ []) do
    limit = Keyword.get(opts, :limit, 100)
    timeout = Keyword.get(opts, :timeout, 5_000)
    # Only query OpsCenter nodes (not fusebox/build_agent nodes)
    all_nodes =
      Enum.filter([node() | Node.list()], fn n ->
        n |> Atom.to_string() |> String.starts_with?("ops_center")
      end)

    # Query cluster nodes (each has its own local VictoriaLogs)
    node_tasks =
      Enum.map(all_nodes, fn target_node ->
        {target_node, Task.async(fn -> query_on_node(target_node, query_string, opts) end)}
      end)

    # B-1613: a peer ops_center node that is not connected would silently drop
    # its whole host from the result — fall back to that host over HTTP.
    {fallbacks, gap_errors} = peer_fallback(all_nodes -- [node()], peer_endpoints())

    # Query remote VictoriaLogs endpoints directly over HTTP
    remote_tasks =
      Enum.map(remote_endpoints() ++ fallbacks, fn {name, url} ->
        {name, Task.async(fn -> query_remote(url, query_string, opts) end)}
      end)

    sourced = node_tasks ++ remote_tasks

    yields =
      sourced
      |> Enum.map(&elem(&1, 1))
      |> Task.yield_many(timeout)
      |> Enum.zip_with(sourced, fn {task, result}, {source, _task} ->
        if is_nil(result), do: Task.shutdown(task, :brutal_kill)
        {source, result}
      end)

    {logs, errors} = collect_results(yields)

    merged =
      logs
      |> Enum.uniq_by(fn entry ->
        {entry["_time"], entry["_msg"], entry["host"] || entry["hostname"]}
      end)
      |> Enum.sort_by(& &1["_time"], :desc)
      |> Enum.take(limit)

    {:ok, merged, gap_errors ++ errors}
  end

  @doc """
  Fold per-source results into `{entries, errors}` (pure; public for tests).

  B-84: a source that did not answer in time, or whose task exited, is an
  ERROR. It used to be dropped, which made an incomplete result look complete
  — and "no lines" must only ever read as "nothing is failing" when every
  source answered.
  """
  @spec collect_results([
          {term(), {:ok, {:ok, [map()]} | {:error, term()}} | {:exit, term()} | nil}
        ]) ::
          {[map()], [{term(), term()}]}
  def collect_results(yields) do
    {logs, errors} =
      Enum.reduce(yields, {[], []}, fn
        {_source, {:ok, {:ok, entries}}}, {logs, errors} -> {[entries | logs], errors}
        {source, {:ok, {:error, reason}}}, {logs, errors} -> {logs, [{source, reason} | errors]}
        {source, nil}, {logs, errors} -> {logs, [{source, :timeout} | errors]}
        {source, {:exit, reason}}, {logs, errors} -> {logs, [{source, {:exit, reason}} | errors]}
        {source, other}, {logs, errors} -> {logs, [{source, {:unexpected, other}} | errors]}
      end)

    {logs |> Enum.reverse() |> Enum.concat(), Enum.reverse(errors)}
  end

  defp query_on_node(target_node, query_string, opts) when target_node == node() do
    query(query_string, opts)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp query_on_node(target_node, query_string, opts) do
    :erpc.call(target_node, __MODULE__, :query, [query_string, opts], 5_000)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, inspect(reason)}
  end

  @doc """
  Get hit counts from all cluster nodes and remote endpoints, merged by timestamp bucket.
  """
  def hits_cluster(query_string, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 5_000)

    all_nodes =
      Enum.filter([node() | Node.list()], fn n ->
        n |> Atom.to_string() |> String.starts_with?("ops_center")
      end)

    node_tasks =
      Enum.map(all_nodes, fn target_node ->
        Task.async(fn -> hits_on_node(target_node, query_string, opts) end)
      end)

    remote_tasks =
      Enum.map(remote_endpoints(), fn {_name, url} ->
        Task.async(fn -> hits_remote(url, query_string, opts) end)
      end)

    all_tasks = node_tasks ++ remote_tasks

    results =
      all_tasks
      |> Task.yield_many(timeout)
      |> Enum.reduce(%{}, fn
        {_task, {:ok, {:ok, data}}}, acc ->
          merge_hits(acc, data)

        {task, nil}, acc ->
          Task.shutdown(task, :brutal_kill)
          acc

        _, acc ->
          acc
      end)

    {:ok, results}
  end

  defp hits_on_node(target_node, query_string, opts) when target_node == node() do
    hits(query_string, opts)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp hits_on_node(target_node, query_string, opts) do
    :erpc.call(target_node, __MODULE__, :hits, [query_string, opts], 5_000)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, inspect(reason)}
  end

  defp query_remote(remote_url, query_string, opts) do
    start = Keyword.get(opts, :start, "1h")
    limit = Keyword.get(opts, :limit, 100)

    params = URI.encode_query(%{"query" => query_string, "start" => start, "limit" => limit})
    end_param = Keyword.get(opts, :end)
    params = if end_param, do: params <> "&end=#{URI.encode(end_param)}", else: params

    case select_get(remote_url, "/select/logsql/query?#{params}",
           headers: [{"accept", "application/stream+json"}],
           receive_timeout: 5_000,
           decode_body: false
         ) do
      {:ok, %{status: 200, body: body}} ->
        entries =
          body
          |> String.split("\n", trim: true)
          |> Enum.map(&Jason.decode!/1)
          |> Enum.map(&normalize_entry/1)

        {:ok, entries}

      {:ok, %{status: status, body: body}} ->
        {:error, {:http, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp hits_remote(remote_url, query_string, opts) do
    start = Keyword.get(opts, :start, "1h")
    step = Keyword.get(opts, :step, "5m")

    params = URI.encode_query(%{"query" => query_string, "start" => start, "step" => step})
    end_param = Keyword.get(opts, :end)
    params = if end_param, do: params <> "&end=#{URI.encode(end_param)}", else: params

    case select_get(remote_url, "/select/logsql/hits?#{params}", receive_timeout: 10_000) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: status, body: body}} -> {:error, {:http, status, body}}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp merge_hits(acc, %{"hits" => hits}) when is_list(hits) do
    Enum.reduce(hits, acc, fn %{"timestamps" => ts, "values" => vs}, acc2 ->
      ts
      |> Enum.zip(vs)
      |> Enum.reduce(acc2, fn {timestamp, value}, m ->
        count = parse_hit_value(value)
        Map.update(m, timestamp, count, &(&1 + count))
      end)
    end)
  end

  defp merge_hits(acc, _), do: acc

  defp parse_hit_value(v) when is_integer(v), do: v
  defp parse_hit_value(v) when is_binary(v), do: String.to_integer(v)
  defp parse_hit_value(_), do: 0

  @doc """
  B-3079 (pure): the select URL for a VictoriaLogs base URL. An ingest URL on
  `:9428` (every configured endpoint is one) maps to the store's authenticated
  listener on `select_port`; any other URL, or a `nil` port (select auth not
  configured — dev, test), is returned unchanged.
  """
  @spec select_url(String.t(), pos_integer() | nil) :: String.t()
  def select_url(url, nil), do: url

  def select_url(url, port) when is_integer(port) do
    case URI.parse(url) do
      %URI{port: @ingest_port} = uri -> URI.to_string(%{uri | port: port})
      _ -> url
    end
  end

  # B-3079: GET a select path from the store's authenticated listener. Without
  # a configured password this is a plain GET against `base` (dev/test).
  #
  # Rollout fallback: a host not yet converted still runs the single
  # pre-B-3079 instance on :9428 and nothing on :9429, so a REFUSED connection
  # retries the old address once. A converted host's :9428 answers select with
  # 400 — then the original refusal is returned, not the misleading 400.
  defp select_get(base, path, req_opts) do
    case select_config() do
      {port, password} when is_integer(port) and is_binary(password) and password != "" ->
        target = select_url(base, port)

        case Req.get(
               target <> path,
               [auth: {:basic, "#{@select_user}:#{password}"}, retry: false] ++ req_opts
             ) do
          {:error, %Req.TransportError{reason: :econnrefused}} = refused when target != base ->
            case Req.get(base <> path, [retry: false] ++ req_opts) do
              {:ok, %{status: 200}} = ok -> ok
              _ -> refused
            end

          other ->
            other
        end

      _ ->
        Req.get(base <> path, req_opts)
    end
  end

  defp select_config do
    config = Application.get_env(:ops_center, __MODULE__, [])
    {Keyword.get(config, :select_port), Keyword.get(config, :select_password)}
  end

  @doc """
  B-5113: does the store accept `password` for select? One authenticated,
  bounded query on the store's select listener (`select_url/2` of this node's
  VictoriaLogs). `:ok`, `{:error, :rejected}` on 401/403, or
  `{:error, {:store_unavailable, reason}}`. The value is never logged.
  """
  @spec verify_select_password(String.t()) ::
          :ok | {:error, :rejected | {:store_unavailable, term()}}
  def verify_select_password(password) when is_binary(password) do
    {port, _} = select_config()
    target = select_url(base_url(), port || 9429)
    params = URI.encode_query(%{"query" => "*", "limit" => 1, "start" => "1m"})

    case Req.get(
           target <> "/select/logsql/query?" <> params,
           [auth: {:basic, "#{@select_user}:#{password}"}, retry: false, receive_timeout: 5_000] ++
             http_opts()
         ) do
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status}} when status in [401, 403] -> {:error, :rejected}
      {:ok, %{status: status}} -> {:error, {:store_unavailable, status}}
      {:error, %{reason: reason}} -> {:error, {:store_unavailable, reason}}
      {:error, other} -> {:error, {:store_unavailable, other}}
    end
  end

  # Test seam (Req.Test): extra Req options for calls to VictoriaLogs.
  defp http_opts, do: Application.get_env(:ops_center, :victorialogs_http_opts, [])

  @doc """
  Check if VictoriaLogs is reachable.
  """
  def healthy? do
    case Req.get("#{base_url()}/health", receive_timeout: 2_000) do
      {:ok, %{status: 200}} -> true
      _ -> false
    end
  end

  # Normalize log entries from different ingestion paths.
  # Syslog-ingested entries may have the real log level embedded in a JSON
  # message body (e.g., Go services logging {"level":"warn","msg":"..."}),
  # while the syslog priority says INFO. Extract the actual level from the
  # message payload when present.
  defp normalize_entry(entry) do
    entry
    |> normalize_level()
    |> normalize_service()
  end

  # Extract level from JSON message body if the _msg looks like structured JSON
  defp normalize_level(%{"_msg" => msg} = entry) when is_binary(msg) do
    case try_parse_json_level(msg) do
      nil -> entry
      level -> Map.put(entry, "level", level)
    end
  end

  defp normalize_level(entry), do: entry

  # Ensure "service" field is populated from "app_name" for syslog-ingested logs
  defp normalize_service(%{"service" => _} = entry), do: entry

  defp normalize_service(%{"app_name" => app_name} = entry) when is_binary(app_name) do
    Map.put(entry, "service", app_name)
  end

  defp normalize_service(entry), do: entry

  @level_names ~w(debug info notice warn warning error critical alert emergency fatal)

  defp try_parse_json_level(msg) do
    # Fast path: only try parsing if it looks like JSON with a level field
    if String.starts_with?(msg, "{") and msg =~ ~s("level") do
      case Jason.decode(msg) do
        {:ok, %{"level" => level}} when is_binary(level) ->
          normalized = String.downcase(level)
          if normalized in @level_names, do: normalize_level_name(normalized)

        _ ->
          nil
      end
    end
  end

  defp normalize_level_name("warn"), do: "warning"
  defp normalize_level_name("fatal"), do: "error"
  defp normalize_level_name(level), do: level
end

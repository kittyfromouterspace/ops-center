defmodule OpsCenter.Traffic.Collector do
  @moduledoc """
  B-3239: fetch one time window of HAProxy request lines from every host that
  serves HAProxy, and say how complete the answer is.

  Each HAProxy host ships its own lines to its own VictoriaLogs (`log tcp@…`,
  B-318), so the window is read host by host with
  `VictoriaLogs.Client.query_server/3` — not `query_cluster/2`, which
  de-duplicates across sources, sorts and truncates to one limit. Lines are
  de-duplicated on `{_time, _msg}` (the pipeline can double-ship, B-2181) and
  kept only inside `[from, to)`.

  The answer is `partial` when any host failed, any host hit the line limit
  (the window was truncated), or no HAProxy host is known at all. A partial
  bucket is stored and drawn as partial, never as a smaller true number
  (B-3238, the B-1465 discipline).
  """

  alias OpsCenter.Domain.Server
  alias OpsCenter.Traffic.LogLine
  alias OpsCenter.VictoriaLogs.Client

  require Logger

  @query "app_name:haproxy"
  @limit 20_000
  @timeout 15_000

  @type result :: %{
          lines: [LogLine.t()],
          partial: boolean(),
          hosts: [String.t()],
          errors: [{String.t(), term()}],
          truncated: [String.t()],
          unparsed: non_neg_integer()
        }

  @doc "Collect `[from, to)`. Options: `:hosts` (override), `:query_fun` (tests)."
  @spec collect(DateTime.t(), DateTime.t(), keyword()) :: result()
  def collect(%DateTime{} = from, %DateTime{} = to, opts \\ []) do
    hosts = Keyword.get_lazy(opts, :hosts, &haproxy_hosts/0)
    query_fun = Keyword.get(opts, :query_fun, &Client.query_server/3)
    query_opts = [start: DateTime.to_iso8601(from), end: DateTime.to_iso8601(to), limit: @limit]

    results =
      hosts
      |> Task.async_stream(fn host -> {host, safe_query(query_fun, host, query_opts)} end,
        timeout: @timeout,
        on_timeout: :kill_task,
        max_concurrency: 4
      )
      |> Enum.zip(hosts)
      |> Enum.map(fn
        {{:ok, result}, _host} -> result
        {{:exit, reason}, host} -> {host, {:error, {:timeout, reason}}}
      end)

    errors = for {host, {:error, reason}} <- results, do: {host, reason}
    entries_by_host = for {host, {:ok, entries}} <- results, do: {host, entries}
    truncated = for {host, entries} <- entries_by_host, length(entries) >= @limit, do: host

    entries =
      entries_by_host
      |> Enum.flat_map(&elem(&1, 1))
      |> Enum.uniq_by(&{&1["_time"], &1["_msg"]})
      |> Enum.filter(&in_window?(&1["_time"], from, to))

    {lines, unparsed} =
      Enum.reduce(entries, {[], 0}, fn entry, {acc, bad} ->
        case LogLine.parse(entry["_msg"]) do
          {:ok, line} -> {[line | acc], bad}
          :error -> {acc, bad + 1}
        end
      end)

    if errors != [] or truncated != [] do
      Logger.warning(
        "Traffic.Collector: partial window #{DateTime.to_iso8601(from)} errors=#{inspect(errors)} truncated=#{inspect(truncated)}"
      )
    end

    %{
      lines: lines,
      partial: hosts == [] or errors != [] or truncated != [],
      hosts: hosts,
      errors: errors,
      truncated: truncated,
      unparsed: unparsed
    }
  end

  defp safe_query(fun, host, opts) do
    result =
      try do
        fun.(host, @query, opts)
      rescue
        e -> {:error, Exception.message(e)}
      end

    case result do
      {:ok, _} ->
        result

      {:error, reason} ->
        # B-3314: idle VictoriaLogs keep-alive connections occasionally come
        # back ":closed"; one retry recovers the common case and keeps the
        # bucket from being marked partial for a transient blip.
        if safe_query_attempts_left(host, reason) do
          safe_query(fun, host, opts)
        else
          result
        end

      other ->
        other
    end
  end

  # One retry per host per window: the warning names the host and reason so a
  # genuinely broken host still shows up in the logs immediately.
  defp safe_query_attempts_left(host, reason) do
    case Process.get({:traffic_query_attempts, host}) do
      nil ->
        Process.put({:traffic_query_attempts, host}, 1)
        Logger.warning("Traffic.Collector: retrying host #{host} — #{inspect(reason)}")
        true

      _used ->
        false
    end
  end

  @doc false
  def in_window?(time, from, to) when is_binary(time) do
    case DateTime.from_iso8601(time) do
      {:ok, t, _} -> DateTime.compare(t, from) != :lt and DateTime.before?(t, to)
      _ -> false
    end
  end

  def in_window?(_, _, _), do: false

  defp haproxy_hosts do
    case Server.names_with_capability("haproxy_serve") do
      {:ok, names} -> names |> MapSet.to_list() |> Enum.sort()
      {:error, _} -> []
    end
  end
end

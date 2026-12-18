defmodule OpsCenter.HAProxyStatus do
  @moduledoc """
  HAProxy backend health across the fleet (B-589).

  The routing analogue of `OpsCenter.ClusterStatus`: for every connected
  Fusebox node it RPCs `Fusebox.HAProxyRuntime.exec("show stat")` against the
  host's runtime socket and parses the CSV into per-(backend, server-line)
  status rows. This closes the heartbeat-≠-HAProxy blind spot — `list_vms` /
  `deployment_status` report heartbeat truth (`health: ok`), which is NOT the
  same as "actually routable" (the B-359 both-edges-0-backends window). Nothing
  else in the MCP surface proves what HAProxy is really serving.

  Read-only. Makes no connections — only RPCs the Fusebox nodes already in
  `Node.list()`. Reading the socket in-process on the host side means no
  dependency on `socat` (which is NOT installed on the hosts; the socket is
  only reachable via `nc -U` from a shell — a field gotcha from the 2026-07-14
  sweep).
  """

  alias OpsCenter.Fleet.FuseboxNodes

  @rpc_timeout 5_000

  @doc """
  Returns `%{error: nil, backends: [row, ...]}` where each row is a map with
  `server`, `backend`, `svname`, `status`, `weight`, `check_status`,
  `check_ms`, `last_change_s`. A host whose socket is unreachable contributes a
  single `%{"server" => ..., "error" => ...}` row rather than failing the whole
  call. `error` is set (and `backends` empty) only when no Fusebox node is
  connected at all.
  """
  def gather do
    case FuseboxNodes.connected() do
      [] ->
        %{error: "No Fusebox node connected", backends: []}

      nodes ->
        %{
          error: nil,
          backends: Enum.flat_map(nodes, fn {node, server} -> fetch(node, server) end)
        }
    end
  end

  defp fetch(node, server) do
    case :rpc.call(node, Fusebox.HAProxyRuntime, :exec, ["show stat"], @rpc_timeout) do
      {:ok, csv} when is_binary(csv) ->
        parse(csv, server)

      {:error, reason} ->
        [%{"server" => server, "error" => "haproxy socket: #{inspect(reason)}"}]

      {:badrpc, reason} ->
        [%{"server" => server, "error" => "rpc failed: #{inspect(reason)}"}]

      other ->
        [%{"server" => server, "error" => "unexpected: #{inspect(other)}"}]
    end
  end

  # HAProxy `show stat` is CSV with a `# pxname,svname,...` header. We locate
  # columns by name (not fixed offsets) so a HAProxy version that adds/reorders
  # columns can't silently misalign the status field.
  @doc false
  # Public only so the CSV parse can be unit-tested against captured output.
  def parse(csv, server) do
    case String.split(csv, "\n", trim: true) do
      [header | rows] ->
        idx =
          header
          |> String.trim_leading("#")
          |> String.trim()
          |> String.split(",")
          |> Enum.with_index()
          |> Map.new()

        Enum.flat_map(rows, &row_map(&1, idx, server))

      _ ->
        []
    end
  end

  defp row_map(line, idx, server) do
    fields = String.split(line, ",")
    get = fn name -> with i when is_integer(i) <- Map.get(idx, name), do: Enum.at(fields, i) end

    pxname = get.("pxname")
    svname = get.("svname")

    if blank?(pxname) or blank?(svname) do
      []
    else
      [
        %{
          "server" => server,
          "backend" => pxname,
          "svname" => svname,
          "status" => get.("status"),
          "weight" => get.("weight"),
          "check_status" => nilify(get.("check_status")),
          "check_ms" => to_int(get.("check_duration")),
          "last_change_s" => to_int(get.("lastchg"))
        }
      ]
    end
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false

  defp nilify(v) when v in [nil, ""], do: nil
  defp nilify(v), do: v

  defp to_int(v) when v in [nil, ""], do: nil

  defp to_int(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> nil
    end
  end
end

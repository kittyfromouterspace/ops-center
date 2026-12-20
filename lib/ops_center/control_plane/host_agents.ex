defmodule OpsCenter.ControlPlane.HostAgents do
  @moduledoc """
  What the host agent (the `fusebox` system project) runs on each server.

  The host agent is not a VM, so it has no replica rows and the reconciler
  does not deploy it. Its project page would otherwise show nothing. This asks
  each server's agent directly, over the cluster connection OpsCenter already
  holds: is it connected, which version, how long up. Read-only, and it works
  with agents of any version because it only calls OTP itself.

  Servers registered as `:vm` run no host agent and are left out.
  """

  alias OpsCenter.Domain.Server
  alias OpsCenter.Topology

  @timeout 3_000

  @type row :: %{
          server: String.t(),
          node: node() | nil,
          connected: boolean(),
          version: String.t() | nil,
          uptime_s: non_neg_integer() | nil,
          current: boolean() | nil
        }

  @doc """
  One row per server, in name order.

  `current` compares the version with `:expected`, the release tag the
  platform is pinned to (`v1.1.3` matches `1.1.3`); `nil` when there is no tag
  or no version to compare.

  Options (for tests): `:node_for`, `:probe`, `:timeout`.
  """
  @spec status(keyword()) :: [row()]
  def status(opts \\ []) do
    node_for = Keyword.get(opts, :node_for, &Topology.fusebox_node/1)
    probe = Keyword.get(opts, :probe, configured_probe())
    timeout = Keyword.get(opts, :timeout, @timeout)
    expected = Keyword.get(opts, :expected)

    servers =
      Server
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&(&1.host_type == :server))
      |> Enum.sort_by(& &1.name)

    servers
    |> Task.async_stream(
      fn server ->
        node = node_for.(server.name)
        {server.name, node, if(node, do: probe.(node), else: :down)}
      end,
      timeout: timeout,
      on_timeout: :kill_task,
      ordered: true
    )
    |> Enum.zip(servers)
    |> Enum.map(fn
      {{:ok, {name, node, {:ok, info}}}, _} -> row(name, node, true, info, expected)
      {{:ok, {name, node, _}}, _} -> row(name, node, false, %{}, expected)
      {{:exit, _}, server} -> row(server.name, nil, false, %{}, expected)
    end)
  end

  defp row(name, node, connected, info, expected) do
    version = info[:version]

    %{
      server: name,
      node: node,
      connected: connected,
      version: version,
      uptime_s: info[:uptime_s],
      current: current?(version, expected)
    }
  end

  defp current?(version, "v" <> tag) when is_binary(version) do
    if tag =~ ~r/\A\d+\.\d+\.\d+\z/, do: version == tag
  end

  defp current?(_version, _expected), do: nil

  defp configured_probe do
    :ops_center |> Application.get_env(__MODULE__, []) |> Keyword.get(:probe, &probe/1)
  end

  @doc "Asks a connected agent for its version and uptime. `:down` otherwise."
  @spec probe(node()) :: {:ok, map()} | :down
  def probe(node) do
    if node in Node.list([:visible, :hidden]) do
      vsn = :erpc.call(node, Application, :spec, [:fusebox, :vsn], @timeout)
      {up_ms, _} = :erpc.call(node, :erlang, :statistics, [:wall_clock], @timeout)
      {:ok, %{version: vsn && to_string(vsn), uptime_s: div(up_ms, 1000)}}
    else
      :down
    end
  rescue
    _ -> {:ok, %{version: nil, uptime_s: nil}}
  catch
    _, _ -> {:ok, %{version: nil, uptime_s: nil}}
  end
end

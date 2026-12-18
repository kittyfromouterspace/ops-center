defmodule OpsCenter.Fleet.FuseboxNodes do
  @moduledoc """
  Enumerate the Fusebox host daemons currently connected over BEAM
  distribution, mapped to their `serverN` name.

  Shared by the live-RPC observability tools (`OpsCenter.HAProxyStatus`,
  `OpsCenter.RunningVms`) that fan out across every host. Like
  `OpsCenter.ClusterStatus`, this only reads `Node.list()` — it never opens a
  connection or probes an unreachable node.
  """

  @doc """
  Connected Fusebox nodes as `[{node, server_name}]`. Node names are
  `fusebox@10.80.N.1`; `server_name` is derived as `"serverN"` from the
  WireGuard octet (falls back to the raw node string if it doesn't match).
  """
  @spec connected() :: [{node(), String.t()}]
  def connected do
    Node.list()
    |> Enum.filter(&fusebox?/1)
    |> Enum.map(&{&1, server_name(&1)})
  end

  defp fusebox?(node), do: node |> Atom.to_string() |> String.starts_with?("fusebox@")

  defp server_name(node) do
    name = Atom.to_string(node)

    with [_, ip] <- String.split(name, "@"),
         server when is_binary(server) <- OpsCenter.Topology.server_for_ip(ip),
         ^ip <- OpsCenter.Topology.wireguard_ip(server) do
      server
    else
      _ -> name
    end
  end
end

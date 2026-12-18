defmodule OpsCenter.ClusterStatus do
  @moduledoc """
  Gathers cluster status by querying Fusebox's looking glass.

  Makes a single RPC call to one connected Fusebox node and asks for its
  view of the cluster. Does NOT create connections or probe nodes — it only
  reads Fusebox's existing cluster state. This avoids side effects and
  timeouts that come from actively probing unreachable nodes.

  Also appends OpsCenter's own peer status (from Node.list, no probing).
  """

  alias OpsCenter.Infrastructure.FirecrackerManager

  @rpc_timeout 5_000

  @doc """
  Returns a map with:
    - `reporter` — the Fusebox node that provided the snapshot (or nil)
    - `nodes` — list of node status maps
    - `error` — error message if the snapshot couldn't be fetched
  """
  def gather do
    case fetch_fusebox_snapshot() do
      {:ok, snapshot} ->
        nodes = enrich_with_ops_center_nodes(snapshot.nodes)

        %{
          reporter: snapshot.reporter,
          timestamp: snapshot.timestamp,
          nodes: nodes,
          error: nil
        }

      {:error, reason} ->
        # Fallback: show just what we know locally
        %{
          reporter: nil,
          timestamp: DateTime.utc_now(),
          nodes: local_ops_center_nodes(),
          error: reason
        }
    end
  end

  defp fetch_fusebox_snapshot do
    # Find a connected Fusebox node — don't try to connect, just check Node.list
    fusebox_nodes =
      Enum.filter(Node.list(), &(&1 |> Atom.to_string() |> String.starts_with?("fusebox@")))

    case fusebox_nodes do
      [] ->
        # No Fusebox node connected — try the first configured one (libcluster
        # should maintain this). Was hardcoded to "server1", decommissioned
        # 2026-06-17 (B-168): this fallback could therefore never succeed, so a
        # genuine "no fusebox connected" state reported the wrong reason. Derive
        # from the live fleet (FLEET_SERVERS) instead of naming a host.
        primary =
          case FirecrackerManager.configured_servers() do
            [first | _] -> FirecrackerManager.fusebox_node(first)
            [] -> nil
          end

        if primary in Node.list() do
          do_rpc(primary)
        else
          {:error, "No Fusebox node connected"}
        end

      [node | _] ->
        do_rpc(node)
    end
  end

  defp do_rpc(node) do
    case :rpc.call(node, Fusebox.ClusterStatus, :snapshot, [], @rpc_timeout) do
      {:badrpc, reason} ->
        {:error, "Fusebox RPC failed: #{inspect(reason)}"}

      snapshot when is_map(snapshot) ->
        {:ok, snapshot}
    end
  end

  defp enrich_with_ops_center_nodes(fusebox_nodes) do
    ops_nodes = local_ops_center_nodes()
    fusebox_nodes ++ ops_nodes
  end

  defp local_ops_center_nodes do
    self_node = node()
    self_version = to_string(Application.spec(:ops_center, :vsn) || "unknown")
    connected = Node.list()

    cluster_peers =
      case System.get_env("CLUSTER_NODES") do
        nil ->
          []

        "" ->
          []

        nodes ->
          nodes
          |> String.split(",", trim: true)
          |> Enum.map(&(&1 |> String.trim() |> String.to_atom()))
      end

    all_nodes = Enum.uniq([self_node | cluster_peers])

    Enum.map(all_nodes, fn n ->
      is_self = n == self_node

      {status, version} =
        if is_self do
          {:connected, self_version}
        else
          if n in connected do
            ver =
              case :rpc.call(n, Application, :spec, [:ops_center, :vsn], @rpc_timeout) do
                {:badrpc, _} -> nil
                v -> to_string(v)
              end

            {:connected, ver}
          else
            {:disconnected, nil}
          end
        end

      %{
        node: n,
        role: :ops_center,
        status: status,
        version: version,
        vm_count: 0,
        self: is_self
      }
    end)
  end
end

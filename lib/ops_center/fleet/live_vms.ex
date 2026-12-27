defmodule OpsCenter.Fleet.LiveVms do
  @moduledoc """
  The VMs of the fleet as their heartbeats report them (B-73).

  The source is `OpsCenter.Domain.ReplicaState`, the same as the MCP tool
  `list_vms`. `OpsCenter.Domain.Vm` (the `vms` table) is not: nothing has
  written it since Consul was retired, so a page that reads it is always empty.

  Two kinds of replica are not VMs and are left out: the host agent, which
  reports a replica but runs on the server itself, and a row the reconciler
  made before the VM existed (no `vm_name`).

  A VM whose heartbeats stopped stays in the list with health `:down`.
  """

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.ReplicaState

  require Ash.Query

  @host_agent_slug "fusebox"

  @type vm :: %{
          id: String.t(),
          name: String.t(),
          mission: String.t(),
          mission_slug: String.t(),
          server: String.t() | nil,
          server_id: String.t(),
          ip: String.t() | nil,
          version: String.t() | nil,
          health: atom(),
          last_heartbeat_at: DateTime.t() | nil
        }

  @doc """
  The VMs, sorted by server and name.

  Options: `:server_id` for one server; `:actor` or `:authorize?` as for
  `Ash.read/2`. A VM whose mission the actor may not read is left out: system
  missions are for platform admins only (B-5043).
  """
  @spec list(keyword()) :: {:ok, [vm()]} | {:error, term()}
  def list(opts) do
    {server_id, read_opts} = Keyword.pop(opts, :server_id)

    query =
      ReplicaState
      |> Ash.Query.filter(not is_nil(vm_name))
      |> Ash.Query.load([:project, :server])
      |> on_server(server_id)

    with {:ok, replicas} <- SafeRead.read(query, read_opts) do
      {:ok,
       replicas
       |> Enum.reject(&(is_nil(&1.project) or &1.project.slug == @host_agent_slug))
       |> Enum.map(&row/1)
       |> Enum.sort_by(&{&1.server || "", &1.name})}
    end
  end

  defp on_server(query, nil), do: query
  defp on_server(query, id), do: Ash.Query.filter(query, server_id == ^id)

  defp row(replica) do
    %{
      id: replica.id,
      name: replica.vm_name,
      mission: replica.project.name,
      mission_slug: replica.project.slug,
      server: replica.server && replica.server.name,
      server_id: replica.server_id,
      ip: replica.observed_ip,
      version: replica.observed_version && String.slice(replica.observed_version, 0, 12),
      health: replica.health,
      last_heartbeat_at: replica.last_heartbeat_at
    }
  end
end

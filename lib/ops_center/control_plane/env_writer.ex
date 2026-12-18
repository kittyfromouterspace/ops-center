defmodule OpsCenter.ControlPlane.EnvWriter do
  @moduledoc """
  Pushes per-server env files for a project by RPC into each target
  server's Fusebox host daemon.

  Replaces the SshProvisioner-driven env push from the legacy pipeline.
  Single point of authority: OpsCenter renders, Fusebox writes the file
  at `/etc/firecracker/<slug>-<server>.env` and `/etc/firecracker/<slug>.env`.

  Failures on any server are logged and returned in the result map but
  never raised — env regeneration is best-effort, and the next cycle
  (a Secret update, a binding edit, a manual `regen_env` mix task run)
  will retry.

  See `docs/future-architecture.md`.
  """

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Topology

  require Logger

  @rpc_timeout 10_000

  @doc """
  Render env content for the project on each target server and write
  via Fusebox.Env.write/2 RPC. Returns
  `%{written: [...], failed: [{server, reason}, ...]}`.
  """
  @spec push(struct()) :: %{written: [String.t()], failed: [{String.t(), term()}]}
  def push(%{} = project) do
    servers =
      project.target_servers || OpsCenter.Infrastructure.FirecrackerManager.configured_servers()

    Enum.reduce(servers, %{written: [], failed: []}, fn server, acc ->
      case push_one(project, server) do
        :ok ->
          %{acc | written: acc.written ++ [server]}

        {:error, reason} ->
          %{acc | failed: acc.failed ++ [{server, reason}]}
      end
    end)
  end

  @doc "Render + push env for one server."
  @spec push_one(struct(), String.t()) :: :ok | {:error, term()}
  def push_one(%{} = project, server_name) when is_binary(server_name) do
    content = EnvBuilder.build(project, server_name)
    canonical_slug = "#{project.slug}-#{server_name}"

    Logger.info("EnvWriter: writing env for #{project.slug} on #{server_name} (#{byte_size(content)} bytes)")

    with {:ok, _} <- write_via_fusebox(server_name, canonical_slug, content),
         # Also write the unsuffixed file so any tools still expecting
         # `<slug>.env` (Ansible, manual ops) see fresh content. Both
         # files have the same content per server.
         {:ok, _} <- write_via_fusebox(server_name, project.slug, content) do
      :ok
    end
  end

  defp write_via_fusebox(server_name, slug, content) do
    case Topology.fusebox_node(server_name) do
      nil ->
        Logger.warning("EnvWriter: no fusebox node mapping for server #{server_name}")
        {:error, :unknown_server}

      node ->
        case :rpc.call(node, Fusebox.Env, :write, [slug, content], @rpc_timeout) do
          {:ok, %{path: path}} ->
            Logger.debug("EnvWriter: wrote #{path} on #{server_name}")
            {:ok, path}

          {:badrpc, reason} ->
            Logger.warning("EnvWriter: RPC failed to #{node}: #{inspect(reason)}")

            {:error, {:rpc, reason}}

          {:error, reason} ->
            Logger.warning("EnvWriter: Fusebox.Env.write failed on #{server_name}: #{inspect(reason)}")

            {:error, reason}

          other ->
            {:error, {:unexpected, other}}
        end
    end
  end
end

defmodule OpsCenter.Infrastructure.FirecrackerManager do
  @moduledoc """
  Manages Firecracker VMs via RPC calls to Fusebox nodes running on each
  host server. Fusebox is a BEAM-native host daemon that replaces the old
  SSH-based `fusebox-ctl` and HTTP-based `fc-hostd` approaches.
  """

  alias OpsCenter.PubSub.Broadcaster
  alias OpsCenter.Topology

  require Logger

  # RPC timeouts by operation type
  # ── Fusebox Node Resolution ──────────────────────────────────────────

  @rpc_timeout_vm_start 180_000
  @rpc_timeout_image_inject 300_000
  @rpc_timeout_ssh_exec 120_000
  @rpc_timeout_default 30_000

  @doc """
  Get the Fusebox node name for a given server (uses mgmt VXLAN IP).

  The node name prefix defaults to `"fusebox"` (production). Tests can
  override via `:fusebox_node_prefix` so an in-process integration peer
  can avoid EPMD collisions with any real `fusebox@…` running on the
  same host (dev VMs).
  """
  def fusebox_node(server_name) do
    mgmt_ip = fusebox_mgmt_ip(server_name)
    config = Application.get_env(:ops_center, __MODULE__, [])
    prefix = Keyword.get(config, :fusebox_node_prefix, "fusebox")
    :"#{prefix}@#{mgmt_ip}"
  end

  @doc "Get the Fusebox node name for a given host IP (bridge gateway)."
  def fusebox_node_for_host(host_ip) do
    :"fusebox@#{mgmt_ip_for_host(host_ip)}"
  end

  # ── VM Lifecycle ──────────────────────────────────────────────────────

  # A server's fc-bridge gateway maps to its WireGuard / Fusebox-mgmt IP (see
  # `OpsCenter.Topology`). Any other address (a VM pool IP, a public IP) is
  # assumed already routable and passed through unchanged.
  defp mgmt_ip_for_host(host_ip) when is_binary(host_ip), do: Topology.mgmt_ip_for_bridge_gateway(host_ip)

  defp mgmt_ip_for_host(host_ip), do: host_ip

  @doc """
  Start a VM on the given host.

  Options:
    - :image (required) — path to the ext4 image
    - :memory — memory in MB (default 512)
    - :cpu — vCPU count (default 1)
    - :ip — fixed IP address (auto-allocated if omitted)
    - :persistent — keep rootfs across stop/start cycles
    - :cluster_bridge — cluster bridge name
    - :cluster_ip — cluster IP address
  """
  def start_vm(host, vm_name, opts \\ []) do
    node = fusebox_node_for_host(host)

    fusebox_opts =
      opts
      |> Keyword.take([:image, :memory, :cpu, :ip, :persistent, :cluster_bridge, :cluster_ip])
      |> Keyword.put_new(:memory, 512)
      |> Keyword.put_new(:cpu, 1)

    Logger.info("FirecrackerManager: starting VM #{vm_name} on #{node}")

    case rpc_call(node, Fusebox.VM, :start, [vm_name, fusebox_opts], @rpc_timeout_vm_start) do
      {:ok, %{ip: ip}} ->
        Broadcaster.broadcast(:vms, vm_name, %{event: :started, vm_name: vm_name})
        {:ok, "Started #{vm_name} at #{ip}"}

      {:ok, result} ->
        Broadcaster.broadcast(:vms, vm_name, %{event: :started, vm_name: vm_name})
        {:ok, "Started #{vm_name}: #{inspect(result)}"}

      {:error, _} = error ->
        error
    end
  end

  @doc "Stop a VM. Use force: true for immediate SIGKILL."
  def stop_vm(host, vm_name, opts \\ []) do
    node = fusebox_node_for_host(host)
    Logger.info("FirecrackerManager: stopping VM #{vm_name} on #{node}")

    case rpc_call(node, Fusebox.VM, :stop, [vm_name, opts], @rpc_timeout_default) do
      :ok ->
        Broadcaster.broadcast(:vms, vm_name, %{event: :stopped, vm_name: vm_name})
        :ok

      {:ok, _} ->
        Broadcaster.broadcast(:vms, vm_name, %{event: :stopped, vm_name: vm_name})
        :ok

      {:error, _} = error ->
        error
    end
  end

  @doc "Get VM status as a map."
  def vm_status(host, vm_name) do
    node = fusebox_node_for_host(host)
    rpc_call(node, Fusebox.VM, :status, [vm_name], @rpc_timeout_default)
  end

  @doc "List all VMs on a host."
  def list_vms(host) do
    node = fusebox_node_for_host(host)

    case rpc_call(node, Fusebox.VM, :list, [], @rpc_timeout_default) do
      {:ok, vms} when is_list(vms) ->
        formatted = Enum.map_join(vms, "\n", &inspect/1)
        {:ok, formatted}

      {:ok, result} ->
        {:ok, inspect(result)}

      {:error, _} = error ->
        error
    end
  end

  # ── Image Management ──────────────────────────────────────────────────
  @doc "Get VM IP address."
  def vm_ip(host, vm_name) do
    node = fusebox_node_for_host(host)

    case rpc_call(node, Fusebox.VM, :ip, [vm_name], @rpc_timeout_default) do
      {:ok, ip} when is_binary(ip) -> {:ok, ip}
      {:ok, result} -> {:ok, inspect(result)}
      {:error, _} = error -> error
    end
  end

  @doc "Get VM logs."
  def vm_logs(host, vm_name, opts \\ []) do
    node = fusebox_node_for_host(host)
    lines = Keyword.get(opts, :lines, 100)
    rpc_call(node, Fusebox.VM, :logs, [vm_name, lines], @rpc_timeout_default)
  end

  # ── VM Communication ──────────────────────────────────────────────────

  @doc """
  Create a deploy image by injecting a release tarball into a base image.
  This is the fast path — copies base, mounts, extracts tarball, unmounts.
  Takes seconds, not minutes.
  """
  def inject_image(host, base_image, release_tarball, output_image, opts \\ []) do
    node = fusebox_node_for_host(host)

    inject_opts =
      maybe_add_opt(
        [base_image: base_image, tarball: release_tarball, output_image: output_image],
        :size,
        Keyword.get(opts, :size)
      )

    Logger.info("FirecrackerManager: injecting image on #{node}")
    rpc_call(node, Fusebox.Image, :inject, [inject_opts], @rpc_timeout_image_inject)
  end

  @doc "Push an environment file to a running VM."
  def push_env(host, vm_name, env_file_path) do
    node = fusebox_node_for_host(host)
    rpc_call(node, Fusebox.Env, :push_to_vm, [vm_name, env_file_path], @rpc_timeout_default)
  end

  @doc """
  Restart the application inside a running VM.

  Pushes fresh env file, gracefully stops the BEAM, then starts the release
  in daemon mode. Uses Fusebox.VM.restart_app/2 via RPC.

  ## Options

    * `:release_name` - Release binary name (default: derived from VM name)
    * `:env_file` - Host-side env file path (default: `/etc/firecracker/{slug}.env`)

  """
  def restart_app(server_name, vm_name, opts \\ []) do
    node = fusebox_node(server_name)
    rpc_call(node, Fusebox.VM, :restart_app, [vm_name, opts], @rpc_timeout_ssh_exec)
  end

  @doc "Execute a command inside a VM via SSH (through the host)."
  def ssh_exec(host, vm_name, command) do
    node = fusebox_node_for_host(host)
    rpc_call(node, Fusebox.SSH, :exec, [vm_name, command], @rpc_timeout_ssh_exec)
  end

  @doc """
  Health check: check the VM's health endpoint.
  Returns :ok or :error.
  """

  # ── Streaming Execution ───────────────────────────────────────────────

  def health_check(host, vm_ip_or_name, path \\ "/health", port \\ 4000) do
    node = fusebox_node_for_host(host)

    case rpc_call(
           node,
           Fusebox.Health,
           :vm_health,
           [vm_ip_or_name, [port: port, path: path]],
           @rpc_timeout_default
         ) do
      :ok -> :ok
      {:ok, _} -> :ok
      _ -> :error
    end
  end

  @doc """
  Clean up old images and dead VMs.
  """
  def cleanup(host, opts \\ []) do
    node = fusebox_node_for_host(host)
    rpc_call(node, Fusebox.Cleanup, :run, [opts], @rpc_timeout_default)
  end

  @doc """
  Run a command on the host via SSH, streaming output line by line.
  Calls `callback.(line)` for each line of output.
  Returns {:ok, full_output} or {:error, {exit_code, output}}.

  Still used for provisioning (rare operation) where streaming output
  to the UI is needed.
  """
  def ssh_streaming(host, command, callback) when is_function(callback, 1) do
    ssh_key = host_ssh_key()
    ssh_user = host_ssh_user()
    executable = System.find_executable("ssh")

    if executable do
      args = [
        "-i",
        ssh_key,
        "-o",
        "ConnectTimeout=10",
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=no",
        "-o",
        "UserKnownHostsFile=/dev/null",
        "#{ssh_user}@#{host}",
        command
      ]

      # ── RPC Helper ─────────────────────────────────────────────────────
      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: args
        ])

      collect_streaming_output(port, callback, [])
    else
      {:error, {:command_not_found, "ssh not found in PATH"}}
    end
  end

  defp collect_streaming_output(port, callback, acc) do
    receive do
      {^port, {:data, data}} ->
        callback.(data)
        collect_streaming_output(port, callback, [data | acc])

      {^port, {:exit_status, 0}} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {^port, {:exit_status, code}} ->
        {:error, {code, acc |> Enum.reverse() |> IO.iodata_to_binary()}}
    after
      600_000 -> {:error, :timeout}
    end
  end

  @doc """
  Robust Fusebox RPC for callers outside the actuator (e.g. MeiliReplication):
  sets the per-node Fusebox cookie + (re)connects before the call and retries once
  on `:nodedown`. Use this instead of a raw `:rpc.call` — ops_center's own release
  cookie differs from Fusebox's, so a raw call only works while a connection the
  reconciler opened happens to be live; a reconnect with the wrong cookie is
  rejected "invalid challenge reply" → badrpc (2026-06-15 meili rpc flakiness).
  """
  @spec fusebox_rpc(node(), module(), atom(), list(), timeout()) :: term()
  def fusebox_rpc(node, module, function, args, timeout), do: rpc_call(node, module, function, args, timeout)

  defp rpc_call(node, module, function, args, timeout) do
    ensure_connected(node)

    case :rpc.call(node, module, function, args, timeout) do
      {:badrpc, :nodedown} ->
        # Connection may have gone stale — reconnect and retry once
        Logger.warning("FirecrackerManager: nodedown on #{node} for #{module}.#{function}, reconnecting and retrying")

        ensure_connected(node, _force = true)

        case :rpc.call(node, module, function, args, timeout) do
          {:badrpc, reason} ->
            Logger.error(
              "FirecrackerManager: Fusebox RPC failed on #{node} — #{module}.#{function} (after retry): #{inspect(reason)}"
            )

            {:error, "Fusebox RPC failed: #{inspect(reason)}"}

          result ->
            result
        end

      {:badrpc, reason} ->
        Logger.error("FirecrackerManager: Fusebox RPC failed on #{node} — #{module}.#{function}: #{inspect(reason)}")

        {:error, "Fusebox RPC failed: #{inspect(reason)}"}

      result ->
        result
    end
  end

  # ── Private Helpers ────────────────────────────────────────────────

  @doc "Ensure BEAM distribution connection to a Fusebox node. Retries connect if force is true."
  def ensure_connected(node, force \\ false) do
    ensure_fusebox_cookie(node)

    connected = node in Node.list()

    if force or not connected do
      case Node.connect(node) do
        true ->
          # Brief pause for dist protocol handshake to complete
          # ── Config ─────────────────────────────────────────────────────────

          Process.sleep(100)
          Logger.debug("FirecrackerManager: connected to #{node}")
          :ok

        false ->
          Logger.warning("FirecrackerManager: failed to connect to #{node}")
          :error

        :ignored ->
          :ok
      end
    else
      :ok
    end
  end

  defp maybe_add_opt(opts, _key, nil), do: opts
  defp maybe_add_opt(opts, key, value), do: Keyword.put(opts, key, value)

  @doc "Get the SSH key path for connecting to the host."
  def host_ssh_key do
    config = Application.get_env(:ops_center, __MODULE__, [])
    Keyword.get(config, :host_ssh_key, "/root/.ssh/host_key")
  end

  @doc "Get the SSH user for connecting to the host."
  def host_ssh_user do
    config = Application.get_env(:ops_center, __MODULE__, [])
    Keyword.get(config, :host_ssh_user, "root")
  end

  @doc "Get the default host IP (bridge gateway when running in VM)."
  def default_host do
    config = Application.get_env(:ops_center, __MODULE__, [])

    Keyword.get_lazy(config, :default_host, fn ->
      Topology.fc_bridge_ip(Topology.default_server())
    end)
  end

  @doc "Get the build VM IP."
  def build_vm_ip do
    config = Application.get_env(:ops_center, __MODULE__, [])

    Keyword.get_lazy(config, :build_vm_ip, fn ->
      Topology.build_agent_host_ip(Topology.default_server())
    end)
  end

  @doc "Get the host IP for a given server name."
  def host_for_server(server_name) do
    config = Application.get_env(:ops_center, __MODULE__, [])
    hosts = Keyword.get(config, :hosts, %{})
    Map.get(hosts, server_name, default_host())
  end

  @doc "Get all configured server names."
  def configured_servers do
    config = Application.get_env(:ops_center, __MODULE__, [])
    hosts = Keyword.get(config, :hosts, %{})
    hosts |> Map.keys() |> Enum.sort()
  end

  @doc """
  Get the WireGuard IP for a given server name.

  Explicit `:wireguard_ips` config wins (lets tests/overrides pin a value);
  otherwise the IP is derived from the server index via `Topology` so a
  newly-registered `serverN` resolves without a config change (B-171).
  """
  def wireguard_ip(server_name) do
    config = Application.get_env(:ops_center, __MODULE__, [])
    wg_ips = Keyword.get(config, :wireguard_ips, %{})
    Map.get(wg_ips, server_name) || Topology.wireguard_ip(server_name)
  end

  # Per-server fc-bridge IP — where host services (PgBouncer, VictoriaLogs)
  # and the Meilisearch container bind, and the address VMs reach them at
  # (local directly, the peer transparently over wg0). Fixed by the network
  # design (manifest N2: an old host 172.20.1.1, an old host 172.20.2.1), so it
  # lives here as a constant alongside the other per-server IP maps rather
  # than being RPC'd from fusebox — it is stable infrastructure, not observed
  # state. NOTE: distinct from `hosts/2`, whose an old host entry is the WG IP.
  # Was `%{"server1" => "172.20.1.1", "server2" => "172.20.2.1"}` — both
  # hosts decommissioned 2026-06-17 (B-168). Dropped rather than updated: the
  # `Topology` fallback below derives 172.20.N.1 from the serverN ordinal and
  # produces the identical value for every host these entries covered, so the
  # table was pure legacy weight that also kept two dead names alive in the code.
  @default_fc_bridge_ips %{}

  @doc """
  Get the fc-bridge IP (host-services / container bind address) for a server.

  Explicit config wins, then the legacy several hosts defaults, then the
  index-derived value from `Topology` so a new `serverN` resolves with no
  config change (B-171).
  """
  def fc_bridge_ip(server_name) do
    config = Application.get_env(:ops_center, __MODULE__, [])
    ips = Keyword.get(config, :fc_bridge_ips, @default_fc_bridge_ips)

    # (the old middle leg `Map.get(@default_fc_bridge_ips, server_name)` was
    # dead: the legacy default table is empty since the cleanup noted above —
    # Elixir 1.20's type system proves it always returns nil)
    Map.get(ips, server_name) || Topology.fc_bridge_ip(server_name)
  end

  @doc """
  Get the Fusebox mgmt IP for a given server name.

  Explicit `:fusebox_mgmt_ips` config wins (tests pin a non-production
  scheme); otherwise it is derived from the server index via `Topology`
  (the mgmt IP is the server's WireGuard IP), so a newly-registered
  `serverN` resolves without a config change (B-171). Returns `nil` for a
  name that is neither configured nor a recognisable `serverN`, so
  `resolve_node/1` callers still surface `{:error, :unknown_server}`.
  """
  def fusebox_mgmt_ip(server_name) do
    config = Application.get_env(:ops_center, __MODULE__, [])
    mgmt_ips = Keyword.get(config, :fusebox_mgmt_ips, %{})
    Map.get(mgmt_ips, server_name) || Topology.fusebox_mgmt_ip(server_name)
  end

  @doc "Set the Fusebox cookie on a remote node so BEAM distribution works."
  def ensure_fusebox_cookie(node) do
    case fusebox_cookie() do
      nil -> :ok
      cookie -> Node.set_cookie(node, cookie)
    end
  end

  defp fusebox_cookie do
    config = Application.get_env(:ops_center, __MODULE__, [])

    case Keyword.get(config, :fusebox_cookie) do
      nil -> nil
      cookie when is_atom(cookie) -> cookie
      cookie when is_binary(cookie) -> String.to_atom(cookie)
    end
  end
end

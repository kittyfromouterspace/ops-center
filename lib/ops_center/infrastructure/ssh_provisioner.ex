defmodule OpsCenter.Infrastructure.SshProvisioner do
  @moduledoc """
  Provisions server-side infrastructure for projects using SSH commands
  to the host machine. Replaces Ansible-based provisioning for the
  Firecracker VM environment.

  Steps:
  1. Allocate a unique VM IP address
  2. Create PostgreSQL user and database
  3. Update PgBouncer (userlist + database entry + reload)
  4. Write environment file at /etc/firecracker/<slug>.env
  5. Create release directory
  """

  alias OpsCenter.Domain.ContainerSecretResolver
  alias OpsCenter.Infrastructure.FirecrackerManager, as: FC
  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @vm_ip_start 20
  @vm_ip_end 254
  @pgbouncer_port 6432
  @cluster_network_prefix "10.10"

  # Derived, not tabulated (B-171: per-server IPs are a pure function of the
  # `serverN` ordinal). This used to be a two-entry map of several hosts with
  # `Map.get(..., "172.20.1.1")` as the default — so EVERY server other than
  # those two silently resolved to 172.20.1.1, which is an old host's fc-bridge
  # address, and an old host was decommissioned 2026-06-17 (B-168). A `a compute host`
  # lookup returned a dead host's IP rather than 172.20.4.1.
  defp pgbouncer_ip(server_name) when is_binary(server_name) do
    OpsCenter.Topology.pgbouncer_ip(server_name)
  end

  defp pgbouncer_ip(_), do: nil

  @doc """
  Provision all server-side infrastructure for a project.
  Returns `{:ok, vm_ip}` on success.
  """
  def provision(project, db_password, secret_key_base, opts \\ []) do
    # B-4852: slug and database_name go unquoted into a shell script and into
    # CREATE ROLE / createdb, so both must be plain SQL identifiers.
    for {field, value} <- [slug: project.slug, database_name: project.database_name] do
      if !safe_identifier?(value) do
        raise ArgumentError, "invalid project #{field} for provisioning: #{inspect(value)}"
      end
    end

    host = FC.default_host()
    project_id = Keyword.get(opts, :project_id)
    network_id = Keyword.get(opts, :network_id)
    release_cookie = Keyword.get(opts, :release_cookie)

    with {:ok, vm_ip} <- allocate_vm_ip(),
         :ok <- log_step(project_id, "==> Allocated VM IP: #{vm_ip}"),
         :ok <- create_postgres_user(host, project.slug, db_password, project_id),
         :ok <- log_step(project_id, "==> PostgreSQL user ready"),
         :ok <- create_postgres_database(host, project.database_name, project.slug, project_id),
         :ok <- log_step(project_id, "==> PostgreSQL database ready"),
         :ok <-
           create_postgres_extensions(
             host,
             project.database_name,
             Keyword.get(opts, :pg_extensions, []),
             project_id
           ),
         :ok <- update_pgbouncer(host, project.slug, project.database_name, project_id),
         :ok <- log_step(project_id, "==> PgBouncer updated"),
         :ok <- setup_cluster_networks(project, network_id, project_id),
         :ok <- log_step(project_id, "==> Cluster networks ready"),
         :ok <-
           write_env_file(host, project, vm_ip, db_password, secret_key_base, project_id,
             network_id: network_id,
             release_cookie: release_cookie
           ),
         :ok <- log_step(project_id, "==> Environment file written"),
         :ok <- create_release_dir(host, project.slug, project_id),
         :ok <- log_step(project_id, "==> Release directory ready") do
      {:ok, vm_ip}
    end
  end

  defp server_index("server" <> n) do
    case Integer.parse(n) do
      {idx, _} -> idx
      :error -> 1
    end
  end

  defp server_index(_), do: 1

  @doc """
  Allocate the next available VM IP (.20-.254) in the default server's
  fc-bridge subnet (`OpsCenter.Topology`). The same IP is safe on all servers because
  each fc-bridge is an isolated L2 domain. Actual routing uses observed_ip.
  """
  def allocate_vm_ip do
    used_octets =
      OpsCenter.Domain.Project
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.vm_ip)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new(fn ip ->
        ip |> String.split(".") |> List.last() |> String.to_integer()
      end)

    case Enum.find(@vm_ip_start..@vm_ip_end, fn octet -> octet not in used_octets end) do
      nil -> {:error, :no_ips_available}
      octet -> {:ok, "#{vm_ip_prefix()}.#{octet}"}
    end
  end

  defp vm_ip_prefix do
    OpsCenter.Topology.default_server()
    |> OpsCenter.Topology.fc_bridge_subnet()
    |> String.replace_suffix(".0", "")
  end

  @doc "B-4852: a lowercase SQL identifier, safe unquoted in shell and SQL."
  @spec safe_identifier?(term()) :: boolean()
  def safe_identifier?(value) when is_binary(value), do: Regex.match?(~r/\A[a-z_][a-z0-9_]{0,62}\z/, value)

  def safe_identifier?(_), do: false

  # ── PostgreSQL ──────────────────────────────────────────────────────

  defp create_postgres_user(host, slug, password, project_id) do
    # Escape single quotes in password for SQL
    escaped_pw = String.replace(password, "'", "''")

    script = """
    sudo -u postgres psql -c "DO \\$\\$
    BEGIN
      IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '#{slug}') THEN
        CREATE ROLE #{slug} WITH LOGIN PASSWORD '#{escaped_pw}';
        RAISE NOTICE 'Created role #{slug}';
      ELSE
        ALTER ROLE #{slug} WITH PASSWORD '#{escaped_pw}';
        RAISE NOTICE 'Updated password for role #{slug}';
      END IF;
    END
    \\$\\$;"
    """

    run_ssh(host, script, project_id)
  end

  defp create_postgres_database(host, db_name, owner, project_id) do
    script = """
    if sudo -u postgres psql -lqt | cut -d \\| -f 1 | grep -qw #{db_name}; then
      echo "Database #{db_name} already exists"
    else
      sudo -u postgres createdb -O #{owner} -E UTF8 #{db_name}
      echo "Created database #{db_name}"
    fi
    """

    run_ssh(host, script, project_id)
  end

  # B-5108: extensions an app's migrations need but its own role may not
  # create (it is not a superuser). Fixed allowlist: the names go into a root
  # shell and SQL, and some extensions (untrusted languages) would hand the
  # app superuser-equivalent power.
  @allowed_extensions ~w(vector pg_trgm citext pgcrypto hstore uuid-ossp)

  @doc "The Postgres extensions provisioning may create."
  def allowed_extensions, do: @allowed_extensions

  @doc "`:ok` when every name is on the allowlist, otherwise an error naming the others."
  def check_extensions(names) when is_list(names) do
    case Enum.reject(names, &(&1 in @allowed_extensions)) do
      [] ->
        :ok

      other ->
        {:error, "extension(s) not allowed: #{Enum.join(other, ", ")}; allowed: #{Enum.join(@allowed_extensions, ", ")}"}
    end
  end

  defp create_postgres_extensions(_host, _db_name, [], _project_id), do: :ok

  defp create_postgres_extensions(host, db_name, extensions, project_id) do
    with :ok <- check_extensions(extensions) do
      script =
        Enum.map_join(extensions, "\n", fn ext ->
          ~s(sudo -u postgres psql -v ON_ERROR_STOP=1 -d #{db_name} -c 'CREATE EXTENSION IF NOT EXISTS "#{ext}"')
        end)

      with :ok <- run_ssh(host, "set -e\n" <> script, project_id) do
        log_step(project_id, "==> PostgreSQL extensions ready: #{Enum.join(extensions, ", ")}")
      end
    end
  end

  # ── PgBouncer ───────────────────────────────────────────────────────

  defp update_pgbouncer(host, slug, db_name, project_id) do
    # Get the SCRAM hash from PostgreSQL, add to PgBouncer userlist,
    # add database entry, and reload
    script = """
    set -e

    # Get SCRAM-SHA-256 hash from PostgreSQL
    HASH=$(sudo -u postgres psql -t -A -c "SELECT rolpassword FROM pg_authid WHERE rolname = '#{slug}'")

    if [ -z "$HASH" ]; then
      echo "ERROR: Could not get password hash for #{slug}"
      exit 1
    fi

    # Add to PgBouncer userlist if not present
    if grep -q '"#{slug}"' /etc/pgbouncer/userlist.txt 2>/dev/null; then
      # Update existing entry
      sed -i 's|^"#{slug}" .*|"#{slug}" "'"$HASH"'"|' /etc/pgbouncer/userlist.txt
      echo "Updated #{slug} in PgBouncer userlist"
    else
      echo '"#{slug}" "'"$HASH"'"' >> /etc/pgbouncer/userlist.txt
      echo "Added #{slug} to PgBouncer userlist"
    fi

    # Add database entry to pgbouncer.ini if not present
    if ! grep -q '^#{db_name} =' /etc/pgbouncer/pgbouncer.ini 2>/dev/null; then
      sed -i '/^\\[databases\\]/a #{db_name} = host=127.0.0.1 port=5432 dbname=#{db_name}' /etc/pgbouncer/pgbouncer.ini
      echo "Added #{db_name} to PgBouncer databases"
    else
      echo "Database #{db_name} already in PgBouncer config"
    fi

    # Reload PgBouncer
    systemctl reload pgbouncer
    echo "PgBouncer reloaded"
    """

    run_ssh(host, script, project_id)
  end

  # ── Cluster Networks ────────────────────────────────────────────────

  defp setup_cluster_networks(_project, nil, _project_id), do: :ok

  defp setup_cluster_networks(project, network_id, project_id) do
    target_servers = project.target_servers || FC.configured_servers()
    configured_servers = FC.configured_servers()

    # Get WireGuard IPs for all target servers
    server_wg_ips =
      for server <- configured_servers,
          server in target_servers,
          do: {server, FC.wireguard_ip(server)}

    # Set up VXLAN + bridge on each target server
    for {server, _wg_ip} <- server_wg_ips do
      host = FC.host_for_server(server)

      # Peer WireGuard IPs (all other servers in the project)
      peer_wg_ips =
        server_wg_ips
        |> Enum.reject(fn {s, _} -> s == server end)
        |> Enum.map(fn {_, ip} -> ip end)

      local_wg_ip = FC.wireguard_ip(server)

      case create_project_network(
             host,
             project.slug,
             network_id,
             local_wg_ip,
             peer_wg_ips,
             project_id
           ) do
        :ok -> :ok
        {:error, reason} -> throw({:network_setup_failed, server, reason})
      end
    end

    :ok
  catch
    {:network_setup_failed, server, reason} ->
      {:error, "Cluster network setup failed on #{server}: #{inspect(reason)}"}
  end

  defp create_project_network(host, slug, network_id, local_wg_ip, peer_wg_ips, project_id) do
    # Truncate slug for bridge name (Linux interface names max 15 chars)
    short_slug = String.slice(slug, 0, 11)
    bridge_name = "br-#{short_slug}"
    vxlan_name = "vx-#{short_slug}"

    # Use server-specific IP (derived from WireGuard IP last octet)
    server_idx = local_wg_ip |> String.split(".") |> List.last() |> String.to_integer()
    bridge_ip = "#{@cluster_network_prefix}.#{network_id}.#{server_idx}"

    # Build peer FDB commands for each remote server
    peer_fdb_cmds =
      Enum.map_join(peer_wg_ips, "\n", fn peer_ip ->
        "bridge fdb append 00:00:00:00:00:00 dev #{vxlan_name} dst #{peer_ip} 2>/dev/null || true"
      end)

    script = """
    set -e

    # Create VXLAN device if it doesn't exist
    if ! ip link show #{vxlan_name} &>/dev/null; then
      ip link add #{vxlan_name} type vxlan id #{network_id} local #{local_wg_ip} dstport 4789
      echo "Created VXLAN device #{vxlan_name} (VNI #{network_id})"
    else
      echo "VXLAN device #{vxlan_name} already exists"
    fi

    # Create bridge if it doesn't exist
    if ! ip link show #{bridge_name} &>/dev/null; then
      ip link add #{bridge_name} type bridge stp_state 0
      ip link set #{bridge_name} mtu 1370
      echo "Created bridge #{bridge_name}"
    else
      echo "Bridge #{bridge_name} already exists"
    fi

    # Attach VXLAN to bridge
    ip link set #{vxlan_name} master #{bridge_name} 2>/dev/null || true
    ip link set #{vxlan_name} mtu 1370
    ip link set #{vxlan_name} up
    ip link set #{bridge_name} up

    # Assign bridge IP (server-specific cluster IP, not .254)
    ip addr add #{bridge_ip}/24 dev #{bridge_name} 2>/dev/null || true

    # Add VXLAN peer FDB entries
    #{peer_fdb_cmds}

    echo "Project network #{bridge_name} ready (#{bridge_ip}/24)"
    """

    run_ssh(host, script, project_id)
  end

  @doc """
  Calculate cluster IP for a project on a given server.
  Returns the IP address on the project's cluster network.
  """
  def cluster_ip(network_id, server_name) do
    server_index = server_index(server_name)
    "#{@cluster_network_prefix}.#{network_id}.#{server_index}"
  end

  @doc """
  Calculate all cluster IPs for a project across its target servers.
  Returns a list of {server_name, cluster_ip} tuples.
  """
  def cluster_ips(network_id, target_servers) do
    for server <- target_servers do
      {server, cluster_ip(network_id, server)}
    end
  end

  # ── Environment File ────────────────────────────────────────────────

  defp write_env_file(host, project, _vm_ip, db_password, secret_key_base, project_id, opts) do
    encoded_pw = URI.encode_www_form(db_password)
    network_id = Keyword.get(opts, :network_id)
    release_cookie = Keyword.get(opts, :release_cookie)

    # Resolve PgBouncer IP based on the project's primary target server
    primary_server = List.first(project.target_servers || FC.configured_servers())
    pb_ip = pgbouncer_ip(primary_server)

    db_url =
      "ecto://#{project.slug}:#{encoded_pw}@#{pb_ip}:#{@pgbouncer_port}/#{project.database_name}"

    # Core env vars every Phoenix app needs
    env_lines = [
      "PHX_SERVER=true",
      "PORT=#{project.port || 4000}",
      "PHX_HOST=#{project.domain}",
      "DATABASE_URL=#{db_url}",
      "SECRET_KEY_BASE=#{secret_key_base}"
    ]

    # Add CHECK_ORIGIN if project has additional domains
    env_lines = maybe_add_check_origin(env_lines, project)

    # Add clustering env vars if network_id is set
    env_lines =
      if network_id do
        release_name = project.release_name || project.slug
        target_servers = project.target_servers || FC.configured_servers()

        # We don't know which server this env file is for at this point,
        # so we include all cluster IPs and let the app resolve its own.
        # The RELEASE_NODE will be set per-server during deploy.
        cluster_ip_list =
          network_id
          |> cluster_ips(target_servers)
          |> Enum.map_join(",", fn {_server, ip} -> "#{release_name}@#{ip}" end)

        env_lines ++
          [
            "RELEASE_DISTRIBUTION=name",
            "RELEASE_COOKIE=#{release_cookie}",
            "CLUSTER_NODES=#{cluster_ip_list}"
          ]
      else
        env_lines
      end

    # Resolve any user-configured container bindings (includes TOKEN_SIGNING_SECRET, CLOAK_KEY, etc.)
    extra_vars =
      try do
        ContainerSecretResolver.resolve(project.slug)
      rescue
        e ->
          Logger.error("SshProvisioner: secret resolution crashed for #{project.slug}: #{Exception.message(e)}")

          %{}
      end

    # Merge extra vars (don't override core or clustering vars)
    core_keys =
      MapSet.new([
        "PHX_SERVER",
        "PORT",
        "PHX_HOST",
        "DATABASE_URL",
        "SECRET_KEY_BASE",
        "RELEASE_DISTRIBUTION",
        "RELEASE_COOKIE",
        "RELEASE_NODE",
        "CLUSTER_NODES",
        "CLUSTER_IP"
      ])

    extra_lines =
      extra_vars
      |> Enum.reject(fn {key, _} -> key in core_keys end)
      |> Enum.map(fn {key, value} -> "#{key}=#{value}" end)

    all_lines = env_lines ++ extra_lines
    content = Enum.join(all_lines, "\n") <> "\n"

    write_env_content(host, project.slug, content, project_id)
  end

  defp write_env_content(host, slug, content, project_id) do
    # Base64-encode to avoid shell escaping issues
    encoded = Base.encode64(content)
    env_path = "/etc/firecracker/#{slug}.env"

    script = """
    mkdir -p /etc/firecracker
    echo '#{encoded}' | base64 -d > #{env_path}
    chmod 600 #{env_path}
    echo "Wrote #{env_path}"
    """

    run_ssh(host, script, project_id)
  end

  # ── Release Directory ───────────────────────────────────────────────

  defp create_release_dir(host, slug, project_id) do
    script = """
    mkdir -p /var/lib/firecracker/releases/#{slug}
    echo "Release directory ready"
    """

    run_ssh(host, script, project_id)
  end

  # ── SSH Helpers ─────────────────────────────────────────────────────

  defp run_ssh(host, script, project_id) do
    callback = fn data ->
      broadcast_log(project_id, data)
    end

    case FC.ssh_streaming(host, script, callback) do
      {:ok, _output} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp log_step(project_id, msg) do
    broadcast_log(project_id, msg <> "\n")
    :ok
  end

  defp broadcast_log(nil, _data), do: :ok

  defp broadcast_log(project_id, data) do
    Broadcaster.broadcast(:provisioning, project_id, %{
      event: :log_output,
      project_id: project_id,
      data: data
    })
  end

  defp maybe_add_check_origin(env_lines, project) do
    all_domains = Enum.uniq([project.domain | project.domains || []])

    if length(all_domains) > 1 do
      origins = Enum.map_join(all_domains, ",", &"https://#{&1}")
      env_lines ++ ["CHECK_ORIGIN=#{origins}"]
    else
      env_lines
    end
  end
end

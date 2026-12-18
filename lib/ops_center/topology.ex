defmodule OpsCenter.Topology do
  @moduledoc """
  Single source of truth for per-server network facts, derived
  arithmetically from a server's index (`serverN` → `N`).

  The addressing scheme is strictly regular. Default plan for `serverN`
  (shared with the host agent's `Fusebox.Config.bridge_network/0`):

  | Fact                                    | Value            |
  |-----------------------------------------|------------------|
  | WireGuard IP (= Fusebox mgmt IP)        | `10.80.N.1`      |
  | fc-bridge subnet                        | `172.20.N.0/24`  |
  | fc-bridge gateway / PgBouncer / syslog  | `172.20.N.1`     |
  | build_agent host VM                     | `172.20.N.11`    |
  | ops_center host VM                      | `172.20.N.12`    |
  | Fusebox node                            | `fusebox@10.80.N.1`  |

  Because every fact is a pure function of the index, registering a new
  host (`server3`, `server4`, …) needs **no code change**: add the row to
  the `servers` table + the Ansible inventory and the control plane
  resolves its node and IPs from here.

  It is intentionally free of DB access so it is safe to call from
  config-hash computation (`EnvBuilder.platform_env_map/2`) and from
  `config/runtime.exs` at release boot.

  ## Configuration

  The table above is the default address plan. Every part is configurable
  (compile-time `config/*.exs`, since this is read during boot):

      config :ops_center, :topology,
        server_name_prefix: "server",         # serverN → N
        server_indexes: %{"alpha" => 1},      # explicit names → index (wins)
        default_server: "server1",            # fallback host for single-host defaults
        wireguard_prefix: "10.80",            # <prefix>.N.1
        bridge_prefix: "172.20",              # <prefix>.(offset+N).0/24
        bridge_octet_offset: 0,
        build_agent_host_octet: 11,
        ops_center_host_octet: 12,
        fusebox_node_prefix: "fusebox",
        cluster_octet_blocks: %{1 => {60, 50}, 2 => {110, 50}}

  ## Addresses from the `servers` table (B-4868)

  A server's WireGuard/mgmt address (and so its Fusebox node) comes from its
  `servers.wireguard_ip` when known: `OpsCenter.Topology.AddressCache` loads
  the table into `:server_addresses` at runtime and writes a JSON cache file
  (`TOPOLOGY_CACHE_FILE`), and `config/runtime.exs` reads that file at boot via
  `apply_address_cache/1`, before any DB is reachable. Precedence on the boot
  dial path: per-host env (`FUSEBOX_MGMT_IP_<NAME>`, ...) > servers table
  (cache) > the derived plan below. A host whose name does not follow
  `serverN` is reachable once its row has an address.

  ## Why arithmetic for the rest

  The `servers` table stores `wireguard_ip` but not the fc-bridge /
  PgBouncer / VM IPs — those have always been *derived* from the network
  design, never stored. Since the whole scheme collapses to the index,
  deriving every fact from `serverN` keeps one formula instead of five
  partially-populated columns, and matches the values already baked into
  every live env file byte-for-byte.
  """

  # Default plan: fc-bridge subnets are 172.20.N.0/24 — server1 → 172.20.1.0/24.
  # Host octets within a server's fc-bridge /24 name fixed platform VMs.
  @defaults [
    server_name_prefix: "server",
    server_indexes: %{},
    default_server: "server1",
    wireguard_prefix: "10.80",
    bridge_prefix: "172.20",
    bridge_octet_offset: 0,
    build_agent_host_octet: 11,
    ops_center_host_octet: 12,
    fusebox_node_prefix: "fusebox",
    # B-4868: name => WireGuard/mgmt address from the servers table (via
    # OpsCenter.Topology.AddressCache and its boot cache file). Wins over the
    # name-derived plan.
    server_addresses: %{},
    # See cluster_host_octet/3 for why this is a block table.
    cluster_octet_blocks: %{1 => {60, 50}, 2 => {110, 50}, 4 => {160, 45}, 5 => {205, 45}}
  ]

  @doc """
  Merge the `:topology` keys of a deployment config file (the
  `OPS_CENTER_EXTRA_CONFIG` file) into the application env now.
  `config/runtime.exs` derives per-host addresses before it imports that file,
  so it calls this first; otherwise those derivations would use the defaults.
  `nil` is a no-op.
  """
  @spec apply_config_file(String.t() | nil) :: :ok
  def apply_config_file(nil), do: :ok

  def apply_config_file(path) when is_binary(path) do
    case path
         |> Config.Reader.read!()
         |> Keyword.get(:ops_center, [])
         |> Keyword.get(:topology) do
      overrides when is_list(overrides) and overrides != [] ->
        current = Application.get_env(:ops_center, :topology, [])
        Application.put_env(:ops_center, :topology, Keyword.merge(current, overrides))

      _ ->
        :ok
    end

    :ok
  end

  defp cfg(key) do
    :ops_center
    |> Application.get_env(:topology, [])
    |> Keyword.get(key, Keyword.fetch!(@defaults, key))
  end

  @doc """
  Parse a canonical server name (`serverN`) to its positive integer index.
  Returns `nil` for anything that is not `server<positive int>` (e.g. the
  `server-1` test-factory names, OS hostnames, or `:unknown`).
  """
  @spec index(String.t()) :: pos_integer() | nil
  def index(name) when is_binary(name) do
    case Map.fetch(cfg(:server_indexes), name) do
      {:ok, n} -> n
      :error -> parse_index(name, cfg(:server_name_prefix))
    end
  end

  def index(_), do: nil

  defp parse_index(name, prefix) do
    with true <- prefix != "" and String.starts_with?(name, prefix),
         {n, ""} when n > 0 <-
           Integer.parse(binary_part(name, byte_size(prefix), byte_size(name) - byte_size(prefix))) do
      n
    else
      _ -> nil
    end
  end

  @doc "True if `name` is a recognisable `serverN` identity this module can resolve."
  @spec known?(String.t()) :: boolean()
  def known?(name), do: index(name) != nil or table_address(name) != nil

  @doc "WireGuard IP for a server (`10.80.N.1`), or `nil` if `name` isn't `serverN`."
  @spec wireguard_ip(String.t()) :: String.t() | nil
  def wireguard_ip(name) do
    case table_address(name) do
      nil -> derived_wireguard_ip(name)
      ip -> ip
    end
  end

  defp derived_wireguard_ip(name) do
    case index(name) do
      nil -> nil
      n -> "#{cfg(:wireguard_prefix)}.#{n}.1"
    end
  end

  defp table_address(name) when is_binary(name), do: Map.get(cfg(:server_addresses), name)
  defp table_address(_), do: nil

  @doc """
  Merge `name => address` pairs (from the servers table) into the topology.
  Entries whose address is not a valid IP literal are dropped.
  """
  @spec put_server_addresses(%{optional(String.t()) => String.t()}) :: :ok
  def put_server_addresses(addresses) when is_map(addresses) do
    valid = for {name, ip} <- addresses, is_binary(name), valid_ip?(ip), into: %{}, do: {name, ip}
    current = Application.get_env(:ops_center, :topology, [])
    merged = Map.merge(Keyword.get(current, :server_addresses, %{}), valid)
    Application.put_env(:ops_center, :topology, Keyword.put(current, :server_addresses, merged))
  end

  @doc """
  Load the servers-table address cache written by
  `OpsCenter.Topology.AddressCache` (boot path, no DB). A missing, unreadable
  or corrupt file is ignored: the derived plan still applies.
  """
  @spec apply_address_cache(String.t() | nil) :: :ok
  def apply_address_cache(nil), do: :ok

  # The path is the operator's TOPOLOGY_CACHE_FILE, never request input.
  # sobelow_skip ["Traversal.FileModule"]
  def apply_address_cache(path) when is_binary(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{} = map} <- decode_json(body) do
      put_server_addresses(map)
    end

    :ok
  end

  defp decode_json(body) do
    {:ok, :json.decode(body)}
  rescue
    _ -> :error
  end

  @doc false
  def valid_ip?(ip) when is_binary(ip), do: match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(ip)))

  def valid_ip?(_), do: false

  @doc """
  Fusebox management IP — identical to the WireGuard IP. Fusebox host
  daemons cluster over the WireGuard mesh, so the mgmt address is the WG IP.
  """
  @spec fusebox_mgmt_ip(String.t()) :: String.t() | nil
  def fusebox_mgmt_ip(name), do: wireguard_ip(name)

  @doc """
  Fusebox node atom for a server: `:"\#{prefix}@\#{mgmt_ip}"`. Returns `nil`
  if `name` isn't `serverN`. Prefix defaults to `"fusebox"` (production);
  tests override it to dodge EPMD collisions.
  """
  @spec fusebox_node(String.t(), String.t()) :: node() | nil
  # Node atoms come from configured prefixes and validated addresses: a
  # bounded set, one per host.
  # sobelow_skip ["DOS.BinToAtom"]
  def fusebox_node(name, prefix \\ nil) do
    prefix = prefix || cfg(:fusebox_node_prefix)

    case fusebox_mgmt_ip(name) do
      nil -> nil
      ip -> :"#{prefix}@#{ip}"
    end
  end

  @doc """
  fc-bridge gateway IP for a server (`172.20.N.1`). This is where
  host services (PgBouncer, VictoriaLogs, the Meilisearch container) bind
  and the address VMs dial — local directly, the peer over wg0.
  """
  @spec fc_bridge_ip(String.t()) :: String.t() | nil
  def fc_bridge_ip(name), do: fc_bridge_host(name, 1)

  @doc """
  fc-bridge `/24` network address for a server (`172.20.N.0`), or `nil`
  if `name` isn't `serverN`. The base the NetworkPool planner carves pool blocks
  out of (B-463).
  """
  @spec fc_bridge_subnet(String.t()) :: String.t() | nil
  def fc_bridge_subnet(name), do: fc_bridge_host(name, 0)

  @doc "PgBouncer / syslog / VictoriaLogs host IP — the fc-bridge gateway (`.1`)."
  @spec pgbouncer_ip(String.t()) :: String.t() | nil
  def pgbouncer_ip(name), do: fc_bridge_ip(name)

  @doc "build_agent host VM fc-bridge IP for a server (`172.20.N.11`)."
  @spec build_agent_host_ip(String.t()) :: String.t() | nil
  def build_agent_host_ip(name), do: fc_bridge_host(name, cfg(:build_agent_host_octet))

  @doc """
  ops_center host VM fc-bridge IP for a server (`172.20.N.12`).

  ops_center runs at a static per-server placement (watchdog-managed, not
  pool-allocated), so its address is fixed by the index rather than looked
  up from a NetworkPool row.
  """
  @spec ops_center_vm_ip(String.t()) :: String.t() | nil
  def ops_center_vm_ip(name), do: fc_bridge_host(name, cfg(:ops_center_host_octet))

  # B-178: per-server host-octet blocks for the per-project VXLAN overlays
  # (10.10.<network_id>.<octet>). This is THE single source for a replica's
  # overlay address — both the actuator (fusebox `cluster_ip` opt → guest
  # eth1) and EnvBuilder (`CLUSTER_IP`/`RELEASE_NODE`/`CLUSTER_NODES` →
  # dist bind) MUST derive from here. Before B-178 they each had their own
  # derivation (replica_servers position vs serverN ordinal) which agreed
  # only for several hosts's historical indexes; on a compute host the placed
  # VM's eth1 and its dist bind disagreed and the BEAM wedged pre-Phoenix
  # (manifest §4 single-writer violation — 2026-06-12 incident).
  #
  # Block table, not arithmetic: several hosts's ranges are FROZEN to the old
  # `index*50 + 10 + rem(byte, 50)` values (live VMs hold those addresses),
  # and a uniform stride overflows the octet at several hosts (`5*50+59 > 255`).
  # several hosts get 45-wide blocks that fit under 250 and stay disjoint:
  #   an old host: 60..109   an old host: 110..159   a compute host: 160..204   a compute host: 205..249
  # New servers need an explicit entry in `:cluster_octet_blocks` (decommissions
  # keep theirs — entries are never renumbered).

  @doc """
  The overlay (eth1 / dist-bind) IP for a project replica:
  `10.10.<network_id>.<octet>` with the octet from `cluster_host_octet/2`.
  Returns nil for a nil network_id or an unknown server (callers fail
  closed: no cluster config rather than a wrong address).
  """
  @spec project_cluster_ip(integer() | nil, String.t(), String.t() | nil, String.t()) ::
          String.t() | nil
  def project_cluster_ip(network_id, server_name, artifact_hash \\ nil, placement_name \\ "default")

  def project_cluster_ip(nil, _name, _hash, _placement), do: nil

  def project_cluster_ip(network_id, server_name, artifact_hash, placement_name) when is_integer(network_id) do
    case cluster_host_octet(server_name, artifact_hash, placement_name) do
      nil -> nil
      octet -> "10.10.#{network_id}.#{octet}"
    end
  end

  @doc """
  Host octet inside a project's overlay /24 for the given server +
  artifact hash. Hash-keyed so old/new VMs coexist during a swap; the
  no-hash form (`octet = serverN`) is kept for legacy callers and matches
  both pre-B-178 derivations.
  """
  @spec cluster_host_octet(String.t(), String.t() | nil, String.t()) :: non_neg_integer() | nil
  def cluster_host_octet(server_name, artifact_hash \\ nil, placement_name \\ "default") do
    with n when is_integer(n) <- index(server_name),
         {base, span} <- Map.get(cfg(:cluster_octet_blocks), n) do
      case artifact_hash do
        hash when is_binary(hash) and byte_size(hash) >= 31 ->
          <<_::binary-size(30), byte::8, _::binary>> = hash
          # B-409: a placement offset disperses two co-located same-slug VMs to
          # DISTINCT octets → distinct overlay IPs → distinct BEAM node names
          # (`<slug>@<ip>`), so they can co-reside + cluster. The placement label
          # lives PAST byte 30, so it must be mixed in explicitly (not via the
          # hash bytes). Offset 0 for "default" → byte-identical.
          base + rem(byte + placement_offset(placement_name), span)

        _ ->
          n
      end
    else
      _ -> nil
    end
  end

  defp placement_offset(name) when name in [nil, "default"], do: 0
  defp placement_offset(placement_name), do: :erlang.phash2(placement_name)

  defp fc_bridge_host(name, host_octet) do
    case index(name) do
      nil -> nil
      n -> "#{cfg(:bridge_prefix)}.#{cfg(:bridge_octet_offset) + n}.#{host_octet}"
    end
  end

  @doc "The host used for single-host defaults (e.g. the default host daemon)."
  @spec default_server() :: String.t()
  def default_server, do: cfg(:default_server)

  @doc "The server name for an index (explicit `server_indexes` names win)."
  @spec name_for_index(pos_integer()) :: String.t()
  def name_for_index(n) when is_integer(n) and n > 0 do
    case Enum.find(cfg(:server_indexes), fn {_name, i} -> i == n end) do
      {name, _} -> name
      nil -> cfg(:server_name_prefix) <> Integer.to_string(n)
    end
  end

  @doc """
  The server an address belongs to: its WireGuard/mgmt IP (`<wg>.N.1`) or any
  address inside its fc-bridge /24. `nil` for anything else.
  """
  @spec server_for_ip(String.t()) :: String.t() | nil
  def server_for_ip(ip) when is_binary(ip) do
    case Enum.find(cfg(:server_addresses), fn {_name, addr} -> addr == ip end) do
      {name, _} ->
        name

      nil ->
        case wireguard_index(ip) || bridge_index(ip) do
          nil -> nil
          n -> name_for_index(n)
        end
    end
  end

  def server_for_ip(_), do: nil

  @doc """
  Map a server's fc-bridge gateway (`.1`) to its mgmt IP; any other address
  (a VM pool IP, a public IP) is returned unchanged.
  """
  @spec mgmt_ip_for_bridge_gateway(String.t()) :: String.t()
  def mgmt_ip_for_bridge_gateway(ip) when is_binary(ip) do
    case bridge_index_and_host(ip) do
      {n, "1"} -> "#{cfg(:wireguard_prefix)}.#{n}.1"
      _ -> ip
    end
  end

  defp wireguard_index(ip) do
    with {:ok, rest} <- strip_prefix(ip, cfg(:wireguard_prefix)),
         [third, "1"] <- String.split(rest, "."),
         {n, ""} when n > 0 <- Integer.parse(third) do
      n
    else
      _ -> nil
    end
  end

  defp bridge_index(ip) do
    case bridge_index_and_host(ip) do
      {n, _host} -> n
      nil -> nil
    end
  end

  defp bridge_index_and_host(ip) do
    with {:ok, rest} <- strip_prefix(ip, cfg(:bridge_prefix)),
         [third, host] <- String.split(rest, "."),
         {octet, ""} <- Integer.parse(third),
         n when n > 0 <- octet - cfg(:bridge_octet_offset) do
      {n, host}
    else
      _ -> nil
    end
  end

  defp strip_prefix(ip, prefix) do
    p = prefix <> "."

    if String.starts_with?(ip, p),
      do: {:ok, binary_part(ip, byte_size(p), byte_size(ip) - byte_size(p))},
      else: :error
  end
end

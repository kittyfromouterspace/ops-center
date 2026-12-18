defmodule OpsCenter.Domain.Server do
  @moduledoc false
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Domain.Server

  postgres do
    table "servers"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :by_status, args: [:status]
    define :by_name, args: [:name]
    define :create
    define :update
    define :destroy
    define :register_self
    define :drain, args: [:server_id]
    define :bring_online, args: [:server_id]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :name,
        :hostname,
        :ip_address,
        :wireguard_ip,
        :host_type,
        :role,
        :status,
        :cpu_count,
        :memory_gb,
        :disk_gb,
        :metadata
      ]
    end

    # B-822: a host registering ITSELF when it first reports host facts.
    #
    # the db voter — a PG streaming replica, a Patroni raft voter and the host of
    # every offsite backup — was absent from this table entirely, so its
    # `db-backup.service` could fail nightly for two weeks with nothing able to
    # see it: `ControlPlaneUnitFailed` reads `host_facts`, and `host_facts`
    # 404s for a server that has no row. The bootstrap had to come from
    # somewhere, and §1.4 says reality reports itself.
    #
    # Deliberately NOT keyed on consul (that identity is dead — the only rows
    # carrying it are decommissioned several hosts). Keyed on `name`, and
    # `upsert_fields` is narrow on purpose: a re-registration refreshes address
    # and class metadata but must never resurrect a `status` an operator set,
    # so draining a host cannot be undone by its own reporter.
    create :register_self do
      accept [
        :name,
        :hostname,
        :ip_address,
        :wireguard_ip,
        # B-3043: the reporter declares what kind of host it runs on.
        :host_type,
        :metadata,
        :status,
        # B-1189: hardware facts, because a self-registered host was otherwise
        # invisible to every capacity calculation. `HostCapacity` (B-1187) and
        # B-1021's `capacity = memory_gb - reservations - headroom` both start
        # from `memory_gb`; for the db voter — which is in this table ONLY because it
        # registered itself (B-822) — that column was nil, so capacity resolved
        # to :unknown and the check silently failed open. A host knows its own
        # CPU/RAM/disk better than any inventory file does, and §1.4 says
        # reality reports itself.
        :cpu_count,
        :memory_gb,
        :disk_gb
      ]

      upsert? true
      upsert_identity :unique_name

      # `status` is accepted (so a first registration lands `:online` rather than
      # the resource default `:offline` — a host that is actively reporting is
      # plainly not offline, and anything filtering on status would wrongly skip
      # it) but is NOT in upsert_fields: once the row exists, status belongs to
      # the operator. A reporter must never be able to undo a drain.
      # B-1189: hardware facts refresh on re-registration, like address and class.
      # Host-wins is right for these specifically — they are physical facts the
      # reporter measures each run, so a RAM upgrade lands without anyone
      # remembering to edit a row. This is NOT the `status` case: status encodes
      # operator intent (a drain), which a reporter must never undo.
      upsert_fields [
        :hostname,
        :ip_address,
        :wireguard_ip,
        :host_type,
        :metadata,
        :cpu_count,
        :memory_gb,
        :disk_gb
      ]
    end

    update :update do
      accept [
        :name,
        :hostname,
        :ip_address,
        :wireguard_ip,
        :host_type,
        :role,
        :status,
        :cpu_count,
        :memory_gb,
        :disk_gb,
        :last_seen_at,
        :metadata
      ]
    end

    read :by_status do
      argument :status, :atom do
        allow_nil? false
        constraints one_of: [:online, :offline, :draining, :maintenance]
      end

      filter expr(status == ^arg(:status))
    end

    read :by_name do
      argument :name, :string, allow_nil?: false
      get? true
      filter expr(name == ^arg(:name))
    end

    action :drain, :string do
      argument :server_id, :uuid, allow_nil?: false

      run fn input, _context ->
        case Ash.get(Server, input.arguments.server_id, authorize?: false) do
          {:ok, server} ->
            server
            |> Ash.Changeset.for_update(:update, %{status: :draining})
            |> Ash.update(authorize?: false)

            {:ok, "Server #{server.name} draining"}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end

    action :bring_online, :string do
      argument :server_id, :uuid, allow_nil?: false

      run fn input, _context ->
        case Ash.get(Server, input.arguments.server_id, authorize?: false) do
          {:ok, server} ->
            server
            |> Ash.Changeset.for_update(:update, %{status: :online})
            |> Ash.update(authorize?: false)

            {:ok, "Server #{server.name} online"}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
      authorize_if OpsCenter.Access.Checks.FleetOperator
      # Mission users can see servers that host their project VMs
      authorize_if expr(exists(vms.project.memberships, user_id == ^actor(:id)))
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action([:drain, :bring_online]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  # B-3043: a `:server` is a fusebox host on the mesh, so it must carry its
  # WireGuard address (Topology, fusebox node resolution and the HAProxy
  # renderer all assume it). A `:vm` may be off-mesh (vm1/vm2) and leaves it
  # nil rather than writing a blank: `""` is truthy and would win every
  # `wireguard_ip || ip_address` fallback (B-1490).
  validations do
    validate present(:wireguard_ip), where: [attribute_equals(:host_type, :server)]
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
    end

    attribute :hostname, :string do
      allow_nil? false
      public? true
    end

    attribute :ip_address, :string do
      allow_nil? false
      public? true
    end

    # Required for `host_type: :server` (validated above); nil for an off-mesh
    # `:vm` (B-1490 / B-3043).
    attribute :wireguard_ip, :string do
      public? true
    end

    # B-3043: what KIND of host this is, which decides how anything can act on it.
    #
    #   * `:server` — dedicated bare metal on the WireGuard mesh running fusebox.
    #     Every maintenance rung (package apply, unit restart, reboot, the
    #     nftables precheck) executes through its fusebox. every host.
    #   * `:vm` — a cloud VM with NO fusebox executor, reporting through the
    #     host-facts reporter (B-822). the db voter (Patroni voter + Tarsnap host, a
    #     the cloud provider VM) and the project nodes vm1/vm2 (off-mesh).
    #     Planned and monitored like any host, never RPC'd.
    #
    # This replaces inferring the kind from `"fusebox" in metadata.capabilities`
    # at every call site. Ask `fusebox_backed?/1`.
    attribute :host_type, :atom do
      constraints one_of: [:server, :vm]
      allow_nil? false
      default :server
      public? true
    end

    attribute :role, :atom do
      constraints one_of: [:primary, :replica]
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:online, :offline, :draining, :maintenance]
      default :offline
      public? true
    end

    attribute :cpu_count, :integer do
      public? true
    end

    attribute :memory_gb, :integer do
      public? true
    end

    attribute :disk_gb, :integer do
      public? true
    end

    attribute :last_seen_at, :utc_datetime do
      public? true
    end

    attribute :metadata, :map do
      default %{}
      public? true
    end

    timestamps()
  end

  relationships do
    has_many :vms, OpsCenter.Domain.Vm
    has_many :health_checks, OpsCenter.Domain.HealthCheck
    has_many :metrics, OpsCenter.Domain.Metric

    has_many :databases, OpsCenter.Domain.Database do
      destination_attribute :primary_server_id
    end
  end

  identities do
    identity :unique_hostname, [:hostname]

    # B-822: `name` is the identity everything else in the control plane keys on
    # (ProjectIntent.replica_servers, HostFact.server_name, Topology's serverN
    # ordinal). It was never declared unique here, which is why there was no
    # upsert target for a host registering itself — the table's only other
    # identity was `unique_consul_node`, which was nil on every live host
    # (removed in B-867 along with the rest of Consul).
    identity :unique_name, [:name]
  end

  @doc """
  Resolve an inbound server identifier to the canonical `servers.name`.

  Reports from the fleet sometimes carry the OS hostname (`opscenter1`)
  instead of the canonical name (`an old host`) — fusebox's inventory
  Reporter historically used `:inet.gethostname/0` while its heartbeat
  used `SERVER_NAME` (B-106). Matches the incoming value against both
  `name` and `hostname`, returning the canonical `name`. Returns
  `:unknown` for anything that resolves to no server, so callers can
  log + skip instead of persisting a non-canonical vocabulary into
  `present_on_servers` (manifest §4 invariant 1 — one writer, one
  vocabulary, per field).
  """
  @spec resolve_name(String.t()) :: {:ok, String.t()} | :unknown
  def resolve_name(value) when is_binary(value) and value != "" do
    require Ash.Query

    match =
      __MODULE__
      |> Ash.Query.filter(name == ^value or hostname == ^value)
      |> Ash.read(authorize?: false)

    case match do
      {:ok, [%{name: name} | _]} -> {:ok, name}
      _ -> :unknown
    end
  end

  def resolve_name(_), do: :unknown

  @doc """
  Does this host declare `capability`? (B-959)

  `metadata.capabilities` is seeded from `@server_classes` in `release.ex`, the
  same declared intent Ansible reads from `group_vars/{compute,build_hosts,
  db_voters}.yml`. It has been queryable since B-822 and nothing in `lib/` ever
  asked — this is that accessor.

  Asking matters because the alternative is guessing from `status`, and that
  guess is always wrong in the same direction: an online host is assumed to do
  everything. B-866 stalled ArtifactGc against the db voter for 2.7 days that way,
  and B-959 spent every 2-minute tick RPCing a Fusebox onto a Patroni voter that
  has never run one. Both hosts were online and correctly classified; the code
  simply had no question to ask.

  Unknown capability ⇒ false. A host that does not claim a capability does not
  have it — the safe direction, since the caller's next move is to use it.
  """
  def capability?(%{metadata: metadata}, capability) when is_binary(capability) do
    metadata
    |> Kernel.||(%{})
    |> Map.get("capabilities", [])
    |> case do
      list when is_list(list) -> capability in list
      _ -> false
    end
  end

  def capability?(_server, _capability), do: false

  @doc """
  Is this host driven through its own fusebox? (B-3043)

  True only for `host_type: :server`. A `:vm` (the db voter, vm1, vm2) has no
  fusebox node to RPC: every caller that would otherwise reach for one must
  skip it, or route to a human, rather than retrying a `:nodedown` every tick
  (B-959, B-1802).
  """
  def fusebox_backed?(%{host_type: :server}), do: true
  def fusebox_backed?(%{host_type: :vm}), do: false

  # A bare map without `host_type` (a planner/test fixture, a struct built
  # before the attribute existed) falls back to the declared capability, the
  # pre-B-3043 discriminator, so the answer never silently flips to `true`.
  def fusebox_backed?(server), do: capability?(server, "fusebox")

  @doc "The host type of a server row: `:server` or `:vm`."
  def host_type(%{host_type: t}) when t in [:server, :vm], do: t
  def host_type(_), do: nil

  @doc """
  Names of the hosts declaring `capability`, as a MapSet for membership tests.

  Returns `{:ok, names}` or `{:error, reason}` — a caller that cannot read the
  fleet must decide for itself what to do, and must NOT be handed an empty set
  that reads as "no host can do this". That silence-as-absence conflation is the
  same failure the capability field exists to end.
  """
  def names_with_capability(capability) when is_binary(capability) do
    names_where(&capability?(&1, capability))
  end

  @doc """
  Names of the fusebox-backed hosts (`host_type: :server`), as a MapSet (B-3043).
  Same `{:ok, set} | {:error, reason}` contract as `names_with_capability/1`.
  """
  def fusebox_backed_names, do: names_where(&fusebox_backed?/1)

  defp names_where(pred) do
    case Ash.read(__MODULE__, authorize?: false) do
      {:ok, servers} ->
        {:ok,
         servers
         |> Enum.filter(pred)
         |> MapSet.new(& &1.name)}

      {:error, reason} ->
        {:error, reason}
    end
  end
end

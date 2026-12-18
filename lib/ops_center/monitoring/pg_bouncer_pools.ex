defmodule OpsCenter.Monitoring.PgBouncerPools do
  @moduledoc """
  B-2252: **is each host's PgBouncer actually holding connections to the leader
  for the databases its VMs use?** Shared core of `Rules.PgBouncerPoolWedged`
  (detect) and `Convergers.PgBouncerPool` (act), so the two can never disagree
  about what "wedged" means.

  ## The incident

  2026-10-24 12:24 UTC: a compute host's PgBouncer logged ONE `connect timeout (age=15s)`
  to the leader for the `example_app` pool, then a burst of client cancel
  requests. The pool never recovered. For 22 hours it held **zero** server
  connections. Clients queued 120 s and got `query_wait_timeout` or a refusal,
  so both a compute host example_app VMs (web + the single-homed ingest writer) were DOWN
  in HAProxy. Every other signal stayed green or looked wrong:

  * heartbeats / `deployment_status`: converged, health ok;
  * `PgBouncerClientSlots`: 196/1000 sockets — 20%, healthy-looking;
  * `PgBouncerQueueing`: reads one fleet-wide `Database` row with no per-host
    dimension, so it cannot attribute anything to a host;
  * the ops agent blamed "zombie holders" on a compute host and proposed killing
    backends there (B-2252 as originally filed).

  `systemctl restart pgbouncer` on a compute host fixed it instantly.

  ## The signal: the leader's view, per source host

  The leader's `pg_stat_activity`, grouped by `(datname, client_addr)`, says
  exactly which host's pooler holds connections for which database. Each pooler
  dials the leader from its WireGuard IP (`10.80.N.1` → `serverN`, a pure
  function of the ordinal — `OpsCenter.Topology`), and the leader's OWN pooler
  dials over loopback (`databases.ini` → `host=127.0.0.1`).

  A pool with clients keeps at least `min_pool_size` (5) server connections, and
  every app holds a persistent Ecto pool. So a host with a live replica of a
  project whose database shows **0** backends from that host is not idle, it is
  wedged. That is especially true when other hosts hold connections for the same
  database, which proves the leader accepts it.

  This reads from OUTSIDE the pooler, like `PgBouncerClientSlots`, and for the same
  reason: the admin console (`SHOW POOLS`) needs credentials and a working pooler,
  and is least available exactly when it matters.

  ## Visibility is a precondition

  `pg_stat_activity` hides `client_addr` (and `state`, `query`) for sessions the
  current role does not own unless it is a member of `pg_read_all_stats`.
  ops_center's role was not until B-2252, so this signal was invisible. `observe/0`
  reports `visible?: false` in that case, and both consumers decline rather than
  reading "no rows" as "no connections". Otherwise every host would look wedged.
  """

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.Patroni

  # A replica counts toward "this host should have a pool for its DB" only while
  # its app is demonstrably alive (see `fresh?/2`). App heartbeats arrive every
  # ~10 s, slower while a DB call inside the send times out; 3 minutes tolerates
  # that without counting an app that has gone.
  @replica_fresh_seconds 180

  @loopback ~w(127.0.0.1 ::1)

  @type pool_key :: {database :: String.t(), server :: String.t()}

  @doc """
  Everything both consumers need, read once:

    * `visible?` — can this role see other roles' `client_addr`?
    * `counts` — `%{{db, server} => backends}` from the leader's view;
    * `expected` — `MapSet` of `{db, server}` that should have a pool;
    * `leader` — the Patroni leader's member name (loopback attribution).

  `{:error, _}` on any read failure — callers skip the tick, never guess.
  """
  @spec observe() :: {:ok, map()} | {:error, term()}
  def observe do
    with {:ok, visible?} <- stats_visible?(),
         {:ok, rows} <- backend_rows(),
         {:ok, leader} <- leader_name(),
         {:ok, replicas} <- SafeRead.read(ReplicaState, authorize?: false),
         {:ok, projects} <- SafeRead.read(Project, authorize?: false),
         {:ok, servers} <- SafeRead.read(Server, authorize?: false) do
      {:ok,
       %{
         visible?: visible?,
         leader: leader,
         counts: backend_counts(rows, leader),
         expected: expected_pools(replicas, projects, servers, DateTime.utc_now())
       }}
    end
  rescue
    e -> {:error, e}
  end

  # ---- pure core (tested) ----

  @doc """
  The wedged hosts: one entry per server whose pooler holds 0 leader backends
  for at least one database it should be serving, while some OTHER host holds
  backends for that same database (the leader demonstrably accepts it).

  `fleet_wide?` is true when more than one host is wedged in the same tick. That
  shape points at the leader or the network, not at one pooler, and restarting
  poolers would not fix it. The converger declines on it; the rule still reports.
  """
  @spec wedged(%{optional(pool_key()) => non_neg_integer()}, MapSet.t(pool_key())) :: [map()]
  def wedged(counts, expected) do
    by_server =
      expected
      |> Enum.filter(fn {db, server} ->
        Map.get(counts, {db, server}, 0) == 0 and peer_backends(counts, db, server) > 0
      end)
      |> Enum.group_by(fn {_db, server} -> server end, fn {db, _server} -> db end)

    fleet_wide? = map_size(by_server) > 1

    by_server
    |> Enum.sort_by(fn {server, _} -> server end)
    |> Enum.map(fn {server, dbs} ->
      dbs = Enum.sort(dbs)

      %{
        server: server,
        databases: dbs,
        peer_backends: Map.new(dbs, &{&1, peer_backends(counts, &1, server)}),
        fleet_wide?: fleet_wide?
      }
    end)
  end

  @doc """
  `%{{db, server} => backends}` from the leader's `(datname, client_addr, count)`
  rows. Loopback is the leader's own pooler. Unattributable sources (unix-socket
  sessions with a nil address, or anything outside the WireGuard mesh) are
  dropped. They are not a host's pooler.
  """
  @spec backend_counts([{String.t(), String.t() | nil, non_neg_integer()}], String.t() | nil) ::
          %{optional(pool_key()) => non_neg_integer()}
  def backend_counts(rows, leader) do
    Enum.reduce(rows, %{}, fn {db, addr, n}, acc ->
      case server_for_addr(addr, leader) do
        nil -> acc
        server -> Map.update(acc, {db, server}, n, &(&1 + n))
      end
    end)
  end

  @doc "Which host's pooler a leader-side client address belongs to, or nil."
  @spec server_for_addr(String.t() | nil, String.t() | nil) :: String.t() | nil
  def server_for_addr(addr, leader) when addr in @loopback, do: leader

  # A pooler dials the leader from its host's WireGuard address (`<wg>.N.1` in
  # `OpsCenter.Topology`); a bridge address is a VM, not a pooler.
  def server_for_addr(addr, _leader) when is_binary(addr) do
    with name when is_binary(name) <- OpsCenter.Topology.server_for_ip(addr),
         ^addr <- OpsCenter.Topology.wireguard_ip(name) do
      name
    else
      _ -> nil
    end
  end

  def server_for_addr(_addr, _leader), do: nil

  @doc """
  `{db, server}` pairs that should have a live pool: a replica of a project with a
  database runs on that server and its APP is alive (fresh in-VM heartbeat; the VM
  clock only for pump-only replicas, B-2334). build_agent owns no database. It writes the
  ops_center DB as `build_agent_writer` (EnvBuilder), so it maps to `ops_center`.
  """
  @spec expected_pools([map()], [map()], [map()], DateTime.t()) :: MapSet.t(pool_key())
  def expected_pools(replicas, projects, servers, now) do
    db_by_project = Map.new(projects, &{&1.id, database_for(&1)})
    name_by_server = Map.new(servers, &{&1.id, &1.name})

    for r <- replicas,
        fresh?(r, now),
        db = Map.get(db_by_project, r.project_id),
        is_binary(db),
        server = Map.get(name_by_server, r.server_id),
        is_binary(server),
        into: MapSet.new() do
      {db, server}
    end
  end

  defp database_for(%{slug: "build_agent"}), do: "ops_center"
  defp database_for(%{database_name: db}) when is_binary(db) and db not in ["", "none"], do: db
  defp database_for(_), do: nil

  # B-2334: the APP's clock, not the VM's. `last_heartbeat_at` is also bumped by
  # the fusebox host pump whenever the firecracker process is up, so a VM whose
  # app crash-loops at boot stays "fresh" for ever. Such an app never opens an
  # Ecto pool, so its host's pooler correctly holds 0 backends for its database,
  # and this read it as a wedge. 2026-10-27: other_app crash-looped in
  # runtime.exs on a compute host for ~5 h, and the converger restarted a compute host's
  # pgbouncer three times (a blip for every project there) for nothing.
  #
  # The app clock still ticks during a REAL wedge: the in-VM HeartbeatSender
  # posts over HTTP, and its DB-touching parts (pending-migration count,
  # liveness callback) are timeboxed and fail soft. On 2026-10-24 those
  # heartbeats are what carried app_degraded's db_ok=false.
  #
  # A replica that never posted an in-VM heartbeat (nil app clock: pump-only)
  # keeps the VM clock, the same nil exemption the reconciler uses (B-284).
  defp fresh?(replica, now) do
    case Map.get(replica, :app_last_heartbeat_at) do
      %DateTime{} = app_ts -> recent?(app_ts, now)
      _ -> recent?(Map.get(replica, :last_heartbeat_at), now)
    end
  end

  defp recent?(%DateTime{} = ts, now), do: DateTime.diff(now, ts, :second) < @replica_fresh_seconds

  defp recent?(_, _now), do: false

  defp peer_backends(counts, db, server) do
    counts
    |> Enum.filter(fn {{d, s}, _n} -> d == db and s != server end)
    |> Enum.reduce(0, fn {_k, n}, acc -> acc + n end)
  end

  # ---- leader reads ----

  @doc """
  Fresh per-database backend count from ONE host's pooler, read from the leader.
  The converger's verify step: proof the restart re-opened the pool, not just
  that systemd says `active`.
  """
  @spec backends_from(String.t(), String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def backends_from(server, db) do
    with {:ok, rows} <- backend_rows(),
         {:ok, leader} <- leader_name() do
      {:ok, rows |> backend_counts(leader) |> Map.get({db, server}, 0)}
    end
  end

  # ops_center's Repo reaches the leader (through its pooler), so pg_stat_activity
  # here is the instance-wide leader view. Client backends only: walsenders and
  # background workers are not pool connections.
  @backend_rows_sql """
  SELECT datname, host(client_addr), count(*)::int
  FROM pg_stat_activity
  WHERE backend_type = 'client backend' AND datname IS NOT NULL
  GROUP BY 1, 2
  """

  defp backend_rows do
    case OpsCenter.Repo.query(@backend_rows_sql, []) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, fn [db, addr, n] -> {db, addr, n} end)}
      {:error, reason} -> {:error, reason}
    end
  end

  @stats_visible_sql """
  SELECT rolsuper OR pg_has_role(current_user, 'pg_read_all_stats', 'USAGE')
  FROM pg_roles WHERE rolname = current_user
  """

  defp stats_visible? do
    case OpsCenter.Repo.query(@stats_visible_sql, []) do
      {:ok, %{rows: [[visible]]}} -> {:ok, visible == true}
      {:ok, _} -> {:ok, false}
      {:error, reason} -> {:error, reason}
    end
  end

  # The leader's name attributes the loopback rows (the leader's own pooler).
  # Without a confirmed leader view those rows would be unattributable, the
  # leader host would read 0 for every database and look wedged, so the tick is
  # skipped instead.
  defp leader_name do
    with {:ok, %{leader_view: true} = cluster} <- Patroni.cluster(),
         name when is_binary(name) <-
           OpsCenter.ControlPlane.Convergers.PatroniMember.leader_name(cluster) do
      {:ok, name}
    else
      _ -> {:error, :no_leader_view}
    end
  end
end

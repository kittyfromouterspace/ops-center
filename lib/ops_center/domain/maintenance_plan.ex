defmodule OpsCenter.Domain.MaintenancePlan do
  @moduledoc """
  B-1539 slice 1: the read-only MCP surface over `OpsCenter.Maintenance.Planner`.

  No data layer, no writes, no privilege. It gathers the observations the planner
  needs from the live control plane and hands them to a pure function:

      host_facts + servers + Patroni + replica_states + build_queue
        -> Planner.plan/2
        -> an ordered, precondition-annotated plan

  Deliberately split this way. The ordering rules are the substance of the epic —
  Patroni leader last, never two compute hosts at once, single-homed services get
  a stated budget, a stale fact refuses rather than guesses — and they are worth
  testing exhaustively without a fleet. `Planner` is therefore pure and this
  module is the only part that touches the world.

  ## Why a plan is worth shipping before an executor

  `plan_host_maintenance` answers a question nobody can currently ask: *does this
  host need a reboot, or just a service restart?* The alert cannot tell you —
  `HostUpdatesPending` says "schedule a drain and bounce" for both cases, because
  one rule covers both. Today a compute host, a build host and a build host each need one
  `systemctl restart fusebox` and no reboot at all. Getting that answer wrong in
  the expensive direction costs an unnecessary maintenance window per host; in
  the cheap direction it costs the 83-day kernel gap that killed a compute host on
  2026-09-03.

  ## Reading the output

  * `rung` — the highest step the host actually needs, or `"converged"`.
  * `actionable` — false when `blockers` is non-empty. The `rung` is still
    reported so you can see what it WOULD be.
  * `steps[].implemented` — true where a dispatch path exists (B-1567:
    `restart_units` runs through an approved `restart_host_unit` proposal;
    B-1571: `apply_updates` through `apply_host_updates` with an explicit
    package list and a pre-apt ZFS snapshot; each step's `implemented_note`
    says how). Steps without a path keep `implemented: false` and a note
    naming the slice that will add it.
  * `human_prerequisites` — steps an agent must never perform (the `nftables`
    role, a Patroni switchover, a config diff), surfaced rather than hidden so
    a plan is honest about where it stops.
  """

  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    authorizers: [Ash.Policy.Authorizer]

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.Patroni
  alias OpsCenter.Maintenance.Planner
  alias OpsCenter.Repo

  require Logger

  actions do
    action :plan_host, :map do
      description """
      Compute the maintenance plan for ONE host: which rung it actually needs \
      (restart_units / apply_updates / reboot_host / review_config / converged), \
      in what order, what must be true first, and what goes down while it happens. \
      Read-only — it plans and never acts. Steps with a dispatch path report \
      `implemented: true` (B-1567: `restart_units` runs through an approved \
      `restart_host_unit` proposal; B-1571: `apply_updates` through \
      `apply_host_updates` with an explicit package list + pre-apt ZFS snapshot); \
      the rest name the slice that will add one.

      Use it before scheduling any host work. The `host_updates_pending` alert says \
      "schedule a drain and bounce" for every case because one rule covers them all; \
      this distinguishes "needs one systemctl restart" from "needs a kernel reboot", \
      which is usually the difference between a 30-second fix and a maintenance window.

      Returns `rung`, `actionable`, `why`, `observation` (fact ages + freshness), \
      `pending`, `blockers` (non-empty means NOT actionable), `cautions` \
      (single-homed services, in-flight builds, pinned-VM config loss), \
      `human_prerequisites` (steps an agent must not perform) and `steps`. \
      For the whole fleet in a safe order, use `plan_fleet_maintenance`.
      """

      argument :server, :string do
        allow_nil? false
        description "Server name, e.g. \"server5\"."
      end

      run fn input, _context ->
        {:ok, plan_host(input.arguments.server)}
      end
    end

    action :plan_fleet, :map do
      description """
      Compute maintenance plans for every host and ORDER them safely. Read-only.

      Ordering is the constraint set, not a preference: hosts needing nothing are \
      omitted, blocked hosts are separated out (they are owed a decision, not a slot), \
      the Patroni leader goes last, compute hosts are serialised against each other \
      (both carry every project and DNS round-robins, so losing both is 100% down), \
      and otherwise the cheapest rung goes first so a fleet of pending unit restarts \
      clears without anyone booking a reboot window.

      `concurrency` is 1 and is stated rather than assumed: one host in maintenance \
      at a time, fleet-wide. Returns `order` (server names in sequence), `plans`, \
      `blocked`, and `converged`. Drill into one host with `plan_host_maintenance`.
      """

      run fn _input, _context -> {:ok, plan_fleet()} end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end
  end

  # --- gathering -----------------------------------------------------------

  @doc false
  def plan_host(server) do
    {hosts, fleet} = observe()

    case Enum.find(hosts, &(&1.server == server)) do
      nil ->
        %{
          "error" => "unknown server #{inspect(server)}",
          "known_servers" => Enum.map(hosts, & &1.server)
        }

      host ->
        Planner.plan(host, fleet)
    end
  end

  @doc false
  def plan_fleet do
    {hosts, fleet} = observe()
    Planner.fleet_plan(hosts, fleet)
  end

  @doc """
  Gather every observation the planner needs: `{hosts, fleet}`.

  Public so a test can assert the SHAPE this produces matches what `Planner`
  consumes. The two drifting apart is the failure mode a pure planner invites —
  the planner would keep passing its own tests while reading keys nothing sets.
  """
  def observe do
    now = DateTime.utc_now()
    servers = safe_servers()
    facts = latest_facts_by_server()
    sole = sole_replica_projects()
    builds = builds_in_flight_by_server()
    patroni = patroni_view()

    hosts =
      servers
      |> Enum.filter(&(&1.status != :offline))
      |> Enum.map(fn server ->
        fact = Map.get(facts, server.name)

        %{
          server: server.name,
          status: server.status,
          class: class_of(server),
          collected_at: fact && fact.collected_at,
          kernel_stale: fact && Map.get(fact, :kernel_stale),
          reboot_required: fact && Map.get(fact, :reboot_required),
          updates: (fact && Map.get(fact, :updates)) || %{},
          sole_replica_projects: Map.get(sole, server.name, []),
          builds_in_flight: Map.get(builds, server.name, 0),
          runs_patroni: runs_patroni?(server),
          runs_fusebox: runs_fusebox?(server),
          host_type: Server.host_type(server)
        }
      end)

    peers =
      Enum.map(hosts, fn h ->
        %{server: h.server, class: h.class, status: h.status, healthy?: healthy?(h)}
      end)

    {hosts, %{now: now, patroni: patroni, peers: peers}}
  end

  # A host is "healthy" for ordering purposes when it is online AND reporting a
  # fresh fact. A host that has gone quiet is not a safe peer to lean on while
  # taking its partner down — that is the whole point of the compute-pair rule.
  defp healthy?(host) do
    host.status == :online and
      match?(%DateTime{}, host.collected_at) and
      DateTime.diff(DateTime.utc_now(), host.collected_at, :second) <
        Planner.host_fact_stale_seconds()
  end

  # Declared capability, not live membership. The planner needs to know a host runs
  # Patroni even when Patroni is the thing that is down — deriving it from the
  # cluster view made the `patroni_unreachable` blocker unreachable in production.
  defp runs_patroni?(server) do
    caps =
      case server.metadata do
        %{"capabilities" => c} when is_list(c) -> c
        _ -> []
      end

    "postgres" in caps or "postgres_voter" in caps
  end

  # B-3043: every maintenance rung executes through the host's fusebox
  # (HostUpdates, HostReboot, unit restarts, HostPrecheck), and whether a host
  # has one is its declared `host_type`. A `:vm` (the db voter, vm1, vm2) is planned
  # but never actionable for the agent.
  defp runs_fusebox?(server), do: Server.fusebox_backed?(server)

  defp class_of(server) do
    case server.metadata do
      %{"class" => class} when is_binary(class) -> class
      _ -> nil
    end
  end

  defp safe_servers do
    case Ash.read(Server, authorize?: false) do
      {:ok, servers} -> servers
      _ -> []
    end
  end

  # host_facts carries one current row per server, but the :latest read is sorted
  # rather than deduped — so fold to the newest per server explicitly instead of
  # trusting the table to contain exactly what we expect.
  defp latest_facts_by_server do
    case Ash.read(HostFact, action: :latest, authorize?: false) do
      {:ok, facts} ->
        Enum.reduce(facts, %{}, fn fact, acc ->
          Map.update(acc, fact.server_name, fact, fn existing ->
            if newer?(fact, existing), do: fact, else: existing
          end)
        end)

      _ ->
        %{}
    end
  end

  defp newer?(%{collected_at: %DateTime{} = a}, %{collected_at: %DateTime{} = b}), do: DateTime.after?(a, b)

  defp newer?(%{collected_at: %DateTime{}}, _), do: true
  defp newer?(_, _), do: false

  # Projects whose ONLY replica row is on one server: taking that host down takes
  # them fully down. coding_agent (a compute host) and example_app_ingest (a compute host) are the
  # standing cases, but this is computed rather than hardcoded so a project that
  # becomes single-homed by accident is caught too.
  defp sole_replica_projects do
    fn ->
      Repo.query("""
      WITH per_project AS (
        SELECT project_id, COUNT(DISTINCT server_id) AS server_count
        FROM replica_states
        WHERE server_id IS NOT NULL
        GROUP BY project_id
      )
      SELECT srv.name, p.slug
      FROM replica_states rs
      JOIN per_project pp ON pp.project_id = rs.project_id AND pp.server_count = 1
      JOIN projects p ON p.id = rs.project_id
      JOIN servers srv ON srv.id = rs.server_id
      ORDER BY srv.name, p.slug
      """)
    end
    |> safe_rows()
    |> Enum.reduce(%{}, fn [server, slug], acc ->
      Map.update(acc, server, [slug], &(&1 ++ [slug]))
    end)
  end

  # `claimed_by` is the builder's node name, `build_agent_<12hex>@<ip>`, and the
  # IP is an fc-bridge address — 172.20.<N>.x resolves to serverN. An
  # unparseable or unclaimed row is counted against no host rather than guessed
  # at: over-reporting an in-flight build would defer a host that is actually free.
  defp builds_in_flight_by_server do
    fn ->
      Repo.query("SELECT claimed_by FROM build_queue WHERE status IN ('queued','building')")
    end
    |> safe_rows()
    |> Enum.reduce(%{}, fn [claimed_by], acc ->
      case server_from_node(claimed_by) do
        nil -> acc
        server -> Map.update(acc, server, 1, &(&1 + 1))
      end
    end)
  end

  @doc false
  def server_from_node(node_name) when is_binary(node_name) do
    # Only an fc-bridge address names the host a VM runs on; a mesh address
    # is the host itself, not a VM on it.
    with [_, ip] <- String.split(node_name, "@"),
         server when is_binary(server) <- OpsCenter.Topology.server_for_ip(ip),
         false <- ip == OpsCenter.Topology.wireguard_ip(server) do
      server
    else
      _ -> nil
    end
  end

  def server_from_node(_), do: nil

  defp patroni_view do
    case Patroni.cluster() do
      {:ok, view} ->
        %{
          reachable: true,
          divergent: Map.get(view, :divergent) == true,
          leader_view: Map.get(view, :leader_view) == true,
          members: Map.get(view, :members) || []
        }

      _ ->
        # Unreachable is reported honestly. Planner treats it as a BLOCKER for any
        # disruptive rung on a Patroni member rather than assuming this host is not
        # the leader — "I could not ask" must fail toward declining.
        %{reachable: false, divergent: false, leader_view: false, members: []}
    end
  end

  # Takes a THUNK rather than a SQL string on purpose. Passing SQL as a variable
  # trips sobelow's SQL.Query check, and the repo already carries four
  # fingerprinted suppressions of exactly that shape — adding a fifth would be
  # suppressing a warning rather than answering it. With the query literal at its
  # own call site there is nothing to suppress: no value reaches `Repo.query/1`
  # that anything could interpolate into.
  #
  # Every query here is read-only and takes no user input, but that is an argument
  # for keeping it structurally obvious, not for annotating it away.
  defp safe_rows(query_fun) do
    case query_fun.() do
      {:ok, %{rows: rows}} ->
        rows

      {:error, reason} ->
        Logger.warning("MaintenancePlan query failed: #{inspect(reason)}")
        []
    end
  rescue
    e ->
      Logger.warning("MaintenancePlan query crashed: #{Exception.message(e)}")
      []
  end
end

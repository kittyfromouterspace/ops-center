defmodule OpsCenter.Infrastructure.HAProxyConfigSync do
  @moduledoc """
  Synchronizes project domain routing to HAProxy via Fusebox.

  When a project's domains are updated, writes HAProxy config snippets
  on each target server via Fusebox RPC, so routing takes effect
  immediately without a redeploy.

  Backends are derived from `ReplicaState.observed_ip` (self-reported by
  Fusebox.HeartbeatPump). Each VM instance gets a unique hash-derived IP
  within its project's fc-bridge pool, so rolling deploys never collide.
  """

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Placements
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.FirecrackerManager

  require Ash.Query
  require Logger

  @doc """
  Re-register a project's HAProxy routing config on all target servers.
  """
  def sync_domains(project) do
    target_servers = project.target_servers || []
    port = project.port || 4000
    replica_ips = fetch_replica_ips(project)

    # Render the domain routing on EVERY HAProxy frontend edge, not only the
    # servers that run a VM. A single-server project behind a multi-edge DNS
    # (e.g. forge.example.org CNAME'd to ops-center.example.org, which round-robins both
    # compute edges) must also route from the PEER edge — the backend is the
    # target VM's fc-bridge IP, reachable cross-host over wg0 (the very list every
    # edge of a 2-server project already carries). `haproxy_edge_servers/0` is the
    # union of all HTTP projects' target_servers (several hosts), which naturally
    # excludes the HAProxy-less build host (a build host is heartbeat-only). Backends
    # stay derived from `target_servers`, so a peer edge points at the target VM.
    edge_servers = Enum.uniq(target_servers ++ haproxy_edge_servers())

    results =
      Enum.map(edge_servers, fn server_name ->
        service_id = "#{project.slug}-#{server_name}"
        domains = all_domains(project)
        backends = build_backends(project, server_name, target_servers, port, replica_ips)

        service_def = %{
          id: service_id,
          name: project.slug,
          servers: backends,
          domains: domains,
          tls: true,
          health_check: %{
            path: project.health_path || "/health",
            interval: "5s",
            timeout: "3s"
          }
        }

        node = fusebox_node_for_server(server_name)

        case register_with_retry(node, service_def) do
          :ok ->
            Logger.info(
              "HAProxyConfigSync: registered #{service_id} on #{server_name} with #{length(domains)} domain(s), #{length(backends)} backend(s)"
            )

            :ok

          {:error, reason} ->
            Logger.error("HAProxyConfigSync: failed on #{server_name}: #{inspect(reason)}")

            {:error, {server_name, reason}}

          {:badrpc, reason} ->
            Logger.error("HAProxyConfigSync: RPC failed on #{server_name}: #{inspect(reason)}")

            {:error, {server_name, reason}}
        end
      end)

    case Enum.find(results, &match?({:error, _}, &1)) do
      nil -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Returns all domains for a project (primary + additional), deduplicated.
  """
  def all_domains(project) do
    additional = project.domains || []
    Enum.uniq([project.domain | additional])
  end

  @map_file "/etc/haproxy/domains.map"
  @wildcard_map_file "/etc/haproxy/domains-wildcard.map"
  # B-5061: `<core host><mount>/` → `be_<project>` for add-on path mounts.
  @paths_map_file "/etc/haproxy/paths.map"
  # B-21: `<host><path>/` → `cron:<slug>/<name>` for every non-public kind-A
  # cron path. `ft_https` 404s a request whose normalised host+path starts
  # with a key (both edge models). The control plane's cron runner reaches
  # replicas directly and never passes through the edge.
  @cron_deny_map_file "/etc/haproxy/cron-deny.map"
  # B-26: `be_<slug> live` for every production project (OpsCenter.Projects.Stage).
  # ft_https sends `X-Robots-Tag: noindex` for every other project backend, so
  # a test site (and one nobody marked) stays out of search engines.
  @stage_live_map_file "/etc/haproxy/stage-live.map"
  # What may reach the stats socket in a key: the socket command is a plain
  # line, so whitespace or a newline would inject a second command.
  @cron_deny_key ~r{\A[a-z0-9][a-z0-9.-]*/[a-z0-9._~!$&'()*+,;=:@%/-]*\z}

  @doc """
  B-604: reconcile the runtime domain → `be_<slug>` routing on every HAProxy edge
  over the socket — no per-domain snippet file, no reload. TWO maps: an EXACT map
  (HAProxy `map()`) and a WILDCARD suffix map (HAProxy `map_end()`) for `*.x`
  domains — the fleet's `*.llf.sh` / `*.other.example.org` subdomains, which the
  file model routes with `-m end .x`. Static-edge only (dormant no-op until the
  B-605 per-host cutover). A domainless project contributes nothing (B-600).
  """
  @spec sync_domain_maps() :: :ok
  def sync_domain_maps do
    case desired_maps() do
      [] ->
        :ok

      maps ->
        Enum.each(haproxy_edge_servers(), fn server_name ->
          node = fusebox_node_for_server(server_name)
          Enum.each(maps, fn {file, pairs} -> sync_one_map(node, server_name, file, pairs) end)
        end)
    end

    :ok
  end

  @doc false
  # Every runtime map the edge routes with, and its desired pairs. The static
  # edge routes with all three. B-13: the file-model edge routes domains with
  # fusebox's assembled ACLs, but still takes add-on path mounts from
  # paths.map when `:addon_edge_mounts` is on (`haproxy_addon_mounts` in the
  # role).
  @spec desired_maps(keyword()) :: [{String.t(), [{String.t(), String.t()}]}]
  def desired_maps(opts \\ []) do
    edge_maps() ++ cron_deny_maps(opts) ++ stage_live_maps()
  end

  # Both edge models. A failed read syncs nothing: an empty map would mark
  # every live site noindex.
  defp stage_live_maps do
    case SafeRead.read(Project, authorize?: false) do
      {:ok, projects} -> [{@stage_live_map_file, stage_live_pairs(projects)}]
      {:error, _} -> []
    end
  end

  @doc "The live-stage map's path on every edge (B-26)."
  def stage_live_map_file, do: @stage_live_map_file

  @doc false
  # Pure: one `{be_<slug>, "live"}` per production project. Public for tests.
  @spec stage_live_pairs([map()]) :: [{String.t(), String.t()}]
  def stage_live_pairs(projects) do
    for p <- projects, OpsCenter.Projects.Stage.production?(p), do: {"be_#{p.slug}", "live"}
  end

  defp edge_maps do
    cond do
      static_edge?() ->
        %{exact: exact, wildcard: wild} = global_map_pairs()

        [
          {@map_file, exact},
          {@wildcard_map_file, wild},
          {@paths_map_file, OpsCenter.Addons.edge_entries()}
        ]

      Application.get_env(:ops_center, :addon_edge_mounts, false) ->
        [{@paths_map_file, OpsCenter.Addons.edge_entries()}]

      true ->
        []
    end
  end

  # A failed read leaves the edges' cron map as it is: syncing an empty list
  # would delete every live deny entry and make every cron path public.
  defp cron_deny_maps(opts) do
    with true <- Application.get_env(:ops_center, :cron_edge_deny, true),
         {:ok, pairs, _undeniable} <- cron_deny_plan(opts) do
      [{@cron_deny_map_file, pairs}]
    else
      _ -> []
    end
  end

  @doc "The cron deny map's path on every edge (B-21)."
  def cron_deny_map_file, do: @cron_deny_map_file

  @doc """
  B-21: the desired cron deny map: one `{key, "cron:<slug>/<name>"}` per domain
  of the project for each cron that is not `public: true`. Paused crons stay
  denied (pausing does not make a path public). Wildcard domains and
  domainless projects contribute nothing.
  """
  @spec cron_deny_pairs() :: [{String.t(), String.t()}]
  def cron_deny_pairs do
    case cron_deny_plan() do
      {:ok, pairs, _undeniable} -> pairs
      {:error, _} -> []
    end
  end

  @doc """
  B-21 review: the deny map and what it can't cover. `{:ok, pairs, undeniable}`
  where `undeniable` lists `"<slug>/<name>"` for every non-public cron that has
  a concrete domain but no derivable key: such a cron is served by the edge, so
  it is logged at error level and shown on /drift as not enforced, never
  dropped silently. `{:error, reason}` when the crons can't be read; callers
  must then leave the live map alone. `read:` replaces the query (tests).
  """
  @spec cron_deny_plan(keyword()) ::
          {:ok, [{String.t(), String.t()}], [String.t()]} | {:error, term()}
  def cron_deny_plan(opts \\ []) do
    read = Keyword.get(opts, :read, &read_non_public_crons/0)

    try do
      {pairs, undeniable} =
        Enum.reduce(read.(), {[], []}, fn c, {pairs, undeniable} ->
          domains = (c.project && all_domains(c.project)) || []
          concrete = Enum.reject(domains, &(is_nil(&1) or String.starts_with?(&1, "*")))
          value = "cron:#{c.project.slug}/#{c.name}"
          keys = for d <- concrete, do: cron_deny_key(d, c.path)

          if Enum.any?(keys, &is_nil/1),
            do: {pairs ++ for(k <- keys, k, do: {k, value}), ["#{c.project.slug}/#{c.name}" | undeniable]},
            else: {pairs ++ Enum.map(keys, &{&1, value}), undeniable}
        end)

      undeniable = Enum.sort(undeniable)

      if undeniable != [] do
        Logger.error(
          "HAProxyConfigSync.cron_deny_plan: no edge deny key for #{Enum.join(undeniable, ", ")}; " <>
            "the public edge serves these cron paths (fix the path or set public: true)"
        )
      end

      {:ok, pairs |> Enum.uniq_by(&elem(&1, 0)) |> Enum.sort(), undeniable}
    rescue
      e ->
        Logger.error("HAProxyConfigSync.cron_deny_plan: crons unreadable, edge map left as is: #{Exception.message(e)}")

        {:error, e}
    end
  end

  defp read_non_public_crons do
    OpsCenter.Domain.Cron
    # Only http crons have a path: check-in (B-42) and command (B-44) crons
    # have nothing to refuse at the edge.
    |> Ash.Query.filter(public == false and kind == :http)
    |> Ash.Query.load(:project)
    |> Ash.read!(authorize?: false)
  end

  @doc """
  Pure: the map key for a domain and a cron path, normalised exactly like
  `ft_https` normalises the request before the lookup (`base,url_dec,lower`,
  port dropped, a trailing `/` added, slashes merged, `/./` removed). The
  query and fragment are dropped first: the edge matches on HAProxy's `base`
  (host + path), never the query. `nil` for a missing or wildcard domain, or
  for anything outside the safe character set (the key is sent as a
  stats-socket command).
  """
  @spec cron_deny_key(String.t() | nil, String.t()) :: String.t() | nil
  def cron_deny_key(domain, path) when is_binary(domain) and is_binary(path) do
    if String.starts_with?(domain, "*") do
      nil
    else
      path = path |> String.split(["?", "#"], parts: 2) |> hd()
      decoded = try do: URI.decode(path), rescue: (_ -> path)

      key =
        (domain <> decoded <> "/")
        |> String.downcase()
        |> String.replace(~r{/+}, "/")
        |> String.replace("/./", "/")
        |> String.replace(~r{/+}, "/")

      if Regex.match?(@cron_deny_key, key), do: key
    end
  end

  def cron_deny_key(_domain, _path), do: nil

  @doc """
  Pure: compare one edge's live map (`Fusebox.HAProxyRuntime.list_map/1`
  result) with the desired pairs: `:in_sync`, `{:drift, missing, extra}` or
  `:unreachable`.
  """
  def edge_status(desired, {:ok, live}) when is_map(live) do
    want = MapSet.new(desired, &elem(&1, 0))
    have = live |> Map.keys() |> MapSet.new()
    missing = want |> MapSet.difference(have) |> Enum.sort()
    extra = have |> MapSet.difference(want) |> Enum.sort()
    if missing == [] and extra == [], do: :in_sync, else: {:drift, missing, extra}
  end

  def edge_status(_desired, _other), do: :unreachable

  @doc """
  B-21: each edge's live cron deny map against the desired one, for /drift.
  Bounded RPCs (3 s each); never raises.
  """
  @spec cron_deny_edges() :: [{String.t(), term()}]
  def cron_deny_edges do
    desired = cron_deny_pairs()

    for server_name <- haproxy_edge_servers() do
      live =
        try do
          :rpc.call(
            fusebox_node_for_server(server_name),
            Fusebox.HAProxyRuntime,
            :list_map,
            [@cron_deny_map_file],
            3_000
          )
        catch
          _, reason -> {:error, reason}
        end

      {server_name, edge_status(desired, live)}
    end
  end

  defp sync_one_map(node, server_name, file, pairs) do
    entry = Map.get(edge_readiness(), {server_name, file})
    now = System.monotonic_time(:millisecond)

    if map_sync_due?(entry, now) do
      result = :rpc.call(node, Fusebox.HAProxyRuntime, :sync_domain_map, [file, pairs], 10_000)

      case map_sync_step(entry, result, now) do
        {:ok, _} ->
          :ok

        {:recovered, _} ->
          Logger.info("HAProxyConfigSync: #{server_name} #{file} is writable again; syncing every tick (B-14)")

          mark_edge_ready(server_name, file)

        {:warn_once, new_entry} ->
          Logger.warning(
            "HAProxyConfigSync: #{server_name} can't take #{file} (#{inspect(new_entry.reason)}). The edge " <>
              "has no writable map file yet: run the haproxy play for that host (for paths.map, with " <>
              "haproxy_addon_mounts: true). Retrying every 5 min, quietly (B-14)."
          )

          put_readiness(server_name, file, new_entry)

        {:quiet, new_entry} ->
          Logger.debug("HAProxyConfigSync: #{server_name} #{file} still not writable (#{inspect(new_entry.reason)})")

          put_readiness(server_name, file, new_entry)

        {:warn, _} ->
          Logger.warning("HAProxyConfigSync.sync_domain_maps: #{server_name} #{file} → #{inspect(result)}")
      end
    end
  end

  # --- B-14: an edge that can't take a map file yet ------------------------------
  #
  # Until the haproxy role has run with the map enabled, the host agent's write
  # fails on the file system (root-owned /etc/haproxy, no file). That is a state,
  # not an event: say it once, retry every 5 minutes, and let Addons.mount_status
  # report it instead of a warning per host per 30 s tick.
  @readiness_key {__MODULE__, :edge_not_ready}
  @not_ready_retry_ms 300_000
  @fs_errors [:eacces, :enoent, :erofs, :enotdir]

  @doc false
  # Pure: what to do with one sync result, given the pair's not-ready entry.
  @spec map_sync_step(map() | nil, term(), integer()) ::
          {:ok | :recovered | :warn, nil} | {:warn_once | :quiet, map()}
  def map_sync_step(nil, :ok, _now), do: {:ok, nil}
  def map_sync_step(%{}, :ok, _now), do: {:recovered, nil}

  def map_sync_step(entry, {:error, reason}, now) when reason in @fs_errors do
    new_entry = %{
      reason: reason,
      since_ms: (entry && entry.since_ms) || now,
      retry_at_ms: now + @not_ready_retry_ms
    }

    {if(entry, do: :quiet, else: :warn_once), new_entry}
  end

  def map_sync_step(_entry, _other, _now), do: {:warn, nil}

  @doc false
  def map_sync_due?(nil, _now), do: true
  def map_sync_due?(%{retry_at_ms: at}, now), do: now >= at

  @doc "The add-on path map's file on every edge."
  def paths_map_file, do: @paths_map_file

  @doc "B-14: `%{{server, file} => %{reason, since_ms, retry_at_ms}}` for edges that can't take a map."
  def edge_readiness, do: :persistent_term.get(@readiness_key, %{})

  @doc "B-14: the edges that can't take `file` yet."
  @spec edge_not_ready(String.t()) :: [String.t()]
  def edge_not_ready(file) do
    for {{server, ^file}, _} <- edge_readiness(), do: server
  end

  @doc false
  def mark_edge_not_ready(server, file, reason) do
    now = System.monotonic_time(:millisecond)

    put_readiness(server, file, %{
      reason: reason,
      since_ms: now,
      retry_at_ms: now + @not_ready_retry_ms
    })
  end

  @doc false
  def mark_edge_ready(server, file) do
    readiness = edge_readiness()

    if Map.has_key?(readiness, {server, file}),
      do: :persistent_term.put(@readiness_key, Map.delete(readiness, {server, file}))

    :ok
  end

  @doc false
  def reset_edge_readiness, do: :persistent_term.erase(@readiness_key)

  # Written only on a change of state, never per tick.
  defp put_readiness(server, file, entry) do
    readiness = edge_readiness()

    if Map.get(readiness, {server, file}) != entry,
      do: :persistent_term.put(@readiness_key, Map.put(readiness, {server, file}, entry))

    :ok
  end

  @doc """
  B-605 cutover PRE-SEED: write BOTH map FILES (exact + wildcard) on every edge
  with the current pairs, so the static frontend routes from the FIRST reloaded
  request (the runtime `sync_domain_maps/0` then keeps them current over the
  socket). Run once, by hand, BEFORE the Ansible `haproxy_static_edge` apply on a
  canary. Not gated on `static_edge?` — an explicit cutover step. Returns `:ok`.
  """
  @spec seed_domain_maps() :: :ok
  def seed_domain_maps do
    %{exact: exact, wildcard: wild} = global_map_pairs()

    Enum.each(haproxy_edge_servers(), fn server_name ->
      node = fusebox_node_for_server(server_name)
      seed_one_map(node, server_name, @map_file, exact)
      seed_one_map(node, server_name, @wildcard_map_file, wild)
    end)
  end

  defp seed_one_map(node, server_name, file, pairs) do
    case :rpc.call(node, Fusebox.StaticEdgeCutover, :seed_domain_map, [pairs, file], 10_000) do
      :ok ->
        Logger.info("HAProxyConfigSync.seed_domain_maps: seeded #{length(pairs)} pairs into #{file} on #{server_name}")

      other ->
        Logger.warning("HAProxyConfigSync.seed_domain_maps: #{server_name} #{file} → #{inspect(other)}")
    end
  end

  @doc false
  @spec global_map_pairs() :: %{
          exact: [{String.t(), String.t()}],
          wildcard: [{String.t(), String.t()}]
        }
  def global_map_pairs do
    case SafeRead.read(Project, authorize?: false) do
      {:ok, projects} -> map_pairs(projects)
      {:error, _} -> %{exact: [], wildcard: []}
    end
  end

  @doc false
  # Pure: split every project domain into an EXACT map pair or a WILDCARD (suffix)
  # map pair. `*.x` → `.x` (matched by HAProxy `map_end`); everything else exact,
  # downcased. A domainless project yields nothing (B-600). Public for tests.
  @spec map_pairs([map()]) :: %{
          exact: [{String.t(), String.t()}],
          wildcard: [{String.t(), String.t()}]
        }
  def map_pairs(projects) do
    {exact, wild} =
      for p <- projects,
          d <- all_domains(p),
          is_binary(d) and d != "",
          reduce: {[], []} do
        {ex, wl} ->
          be = "be_#{p.slug}"

          case classify_domain(d) do
            {:exact, key} -> {[{key, be} | ex], wl}
            {:wildcard, key} -> {ex, [{key, be} | wl]}
          end
      end

    %{exact: Enum.reverse(exact), wildcard: Enum.reverse(wild)}
  end

  @doc false
  # `"*.x"` → `{:wildcard, ".x"}` (HAProxy `map_end` suffix key); else `{:exact,
  # downcased}`. Public for tests.
  @spec classify_domain(String.t()) :: {:exact | :wildcard, String.t()}
  def classify_domain(domain) do
    d = String.downcase(domain)

    if String.starts_with?(d, "*.") do
      {:wildcard, String.replace_prefix(d, "*.", ".")}
    else
      {:exact, d}
    end
  end

  defp static_edge?, do: Application.get_env(:ops_center, :haproxy_static_edge, false)

  @doc """
  Fetches a map of server_name → observed_version for all replicas of
  a project. Returns `%{}` on any DB error.

  Used by `HAProxyDeriver.fingerprint/1` to detect version changes.
  """
  def fetch_replica_versions(project_id) do
    servers =
      case Ash.read(Server, authorize?: false) do
        {:ok, s} -> s
        _ -> []
      end

    server_by_id = Map.new(servers, &{&1.id, &1.name})

    ReplicaState
    |> Ash.Query.filter(project_id == ^project_id)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, replicas} ->
        replicas
        |> Enum.map(fn r ->
          name = Map.get(server_by_id, r.server_id)
          {name, r.observed_version}
        end)
        |> Enum.reject(fn {name, _} -> is_nil(name) end)
        |> Map.new()

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  end

  @doc """
  Fetches a map of server_name → observed_ip for the HTTP-SERVING replicas of a
  project. Returns `%{}` on any DB error.

  B-409: only placements that serve HTTP get into `be_<slug>`. For a co-located
  unified project (example_app web + ingest on a compute host) the http-less ingest VM's
  IP is excluded, so traffic only ever reaches the web placement. Byte-identical
  for a single "default" placement (it resolves to the Project's strategy, so an
  `:http` project includes all its replicas exactly as before).
  """
  def fetch_replica_ips(project) do
    servers =
      case Ash.read(Server, authorize?: false) do
        {:ok, s} -> s
        _ -> []
      end

    server_by_id = Map.new(servers, &{&1.id, &1.name})

    ReplicaState
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, replicas} ->
        replicas
        |> Enum.map(fn r ->
          name = Map.get(server_by_id, r.server_id)
          {name, r.observed_ip, r.placement_name || "default"}
        end)
        |> Enum.reject(fn {name, ip, _placement} -> is_nil(name) or is_nil(ip) or ip == "" end)
        # B-409: drop replicas whose placement is http-less (no HAProxy backend).
        |> Enum.filter(fn {name, _ip, placement} ->
          Placements.http_serving?(project, name, placement)
        end)
        |> Map.new(fn {name, ip, _placement} -> {name, ip} end)

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  end

  # The servers that run a tenant HAProxy frontend = the union of target_servers
  # across all HTTP (non-heartbeat) projects. Self-adjusting and excludes
  # HAProxy-less build hosts: a build host runs heartbeat-only build/parse VMs, so it
  # never appears here (authoring HAProxy there errors :eacces — see the deriver's
  # syncable?/1). ops_center is excluded — Fusebox authors be_ops_center itself.
  # Public (@doc false) for CertIssuer.revoke/1, which must scrub the pem from
  # every edge that distribute_cert ever reached (B-1335).
  @doc false
  @spec haproxy_edge_servers() :: [String.t()]
  def haproxy_edge_servers do
    case Ash.read(Project, authorize?: false) do
      {:ok, projects} ->
        projects
        |> Enum.filter(&http_edge_project?/1)
        |> Enum.flat_map(&(&1.target_servers || []))
        |> Enum.uniq()

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp http_edge_project?(project) do
    project.slug != "ops_center" and
      project.health_check_strategy not in [:heartbeat, "heartbeat"] and
      (project.target_servers || []) != []
  end

  defp build_backends(_project, _local_server, target_servers, port, replica_ips) do
    # Fusebox.HAProxy.register_service expects `servers: [url_string, ...]`
    # (see fusebox/lib/fusebox/haproxy.ex `resolve_servers/1`). Passing
    # `%{address, weight}` maps crashes Fusebox.HAProxy.parse_server_url
    # with :function_clause on URI.parse/1. Phase 2 (commit 1a4c930)
    # shipped the wrong shape, which was invisible until the 2026-05-19
    # migration cutover when the deriver started writing zero-backend
    # configs and no service could route — discovered when external
    # app.example.com et al. went 503 across the board.
    target_servers
    |> Enum.map(fn server_name ->
      case Map.get(replica_ips, server_name) do
        nil -> nil
        ip -> "http://#{ip}:#{port}"
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  # B-080: a single :rpc.call meant a transient fusebox RPC failure (the dist
  # link can drop under load) left THAT server's HAProxy backend stale while
  # the other server synced — the asymmetric 503s on 2026-06-03 (an old host
  # fresh, an old host pinned at a reaped IP). register_service is idempotent
  # (fusebox content-diffs before reloading), so reconnect + retry on :badrpc
  # is safe and keeps both servers consistent within a single sync pass.
  @register_retries 3

  defp register_with_retry(node, service_def, retries \\ @register_retries) do
    FirecrackerManager.ensure_connected(node)

    case :rpc.call(node, Fusebox.HAProxy, :register_service, [service_def], 10_000) do
      {:badrpc, reason} when retries > 0 ->
        Logger.warning("HAProxyConfigSync: :badrpc #{inspect(reason)} on #{node}; reconnect+retry (#{retries} left)")

        Node.disconnect(node)
        Process.sleep(1_000)
        register_with_retry(node, service_def, retries - 1)

      other ->
        other
    end
  end

  # Resolve via FirecrackerManager so explicit `:fusebox_mgmt_ips` config wins
  # and any unconfigured `serverN` falls back to the index-derived node
  # (`OpsCenter.Topology`) — no hardcoded several hosts default (B-171).
  defp fusebox_node_for_server(server_name) do
    FirecrackerManager.fusebox_node(server_name)
  end
end

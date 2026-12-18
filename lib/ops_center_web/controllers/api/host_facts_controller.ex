defmodule OpsCenterWeb.Api.HostFactsController do
  @moduledoc """
  Ingests the per-server host storage facts posted by Fusebox's `HostFactsPump`
  (B-434), on a slow cadence and a SEPARATE path from the liveness heartbeat.

  Auth: the same `INTERNAL_API_TOKEN` bearer the heartbeat + build agent use
  (the `:internal_api` pipeline). Persists one upserted `HostFact` row per server
  (current state), extracting a few derived scalars so the meili-full and
  snapshot-leak failure classes are filterable without walking the arrays.
  Best-effort: a malformed payload is rejected loud, but a persist hiccup never
  500s the pump into a retry storm.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.HostFact
  alias OpsCenter.Domain.Server

  require Ash.Query
  require Logger

  def host_facts(conn, params) do
    with {:ok, server_name} <- fetch_string(params, "server_name"),
         {:ok, server} <- get_or_register_server(server_name, params),
         facts when is_map(facts) <- Map.get(params, "host_facts", %{}),
         {:ok, _row} <- upsert(server, server_name, facts, params) do
      json(conn, %{status: "ok"})
    else
      {:error, :server_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "server_not_found"})

      {:error, msg} when is_binary(msg) ->
        conn |> put_status(:bad_request) |> json(%{error: msg})

      {:error, %Ash.Error.Invalid{} = err} ->
        Logger.warning("host_facts invalid: #{Exception.message(err)}")
        conn |> put_status(:unprocessable_entity) |> json(%{error: "invalid_payload"})

      other ->
        Logger.warning("host_facts unexpected: #{inspect(other)}")
        conn |> put_status(:internal_server_error) |> json(%{error: "internal"})
    end
  end

  defp upsert(server, server_name, facts, params) do
    pools = list_section(facts, "pools")
    datasets = list_section(facts, "datasets")
    mounts = list_section(facts, "mounts")
    # B-1544: `volumes` was collected by fusebox from the day B-872 shipped and
    # NEVER extracted here, so `HostFact.volumes` has always persisted as its
    # `[]` default. The attribute exists, `upsert_for_server` accepts it, the
    # daemon posts it — this one missing line is the whole gap.
    #
    # The cost: `SidecarVolumeCorrupt` is a `:critical` rule written because 5,012
    # ext4 errors on the ingest scratch went unnoticed for weeks. It reads
    # `volumes`. It has therefore been green since it shipped, over a fact that is
    # empty for every host — the exact "silence read as health" failure its own
    # moduledoc is about.
    volumes = list_section(facts, "volumes")
    meili = facts |> Map.get("meili", %{}) |> ensure_map()
    # B-833: the receive side. Absent on a host with no recv base (a builder) —
    # `ensure_map` leaves it `%{}` and the scalars stay nil, so "no recv base"
    # never renders as "received nothing".
    meili_recv = facts |> Map.get("meili_recv", %{}) |> ensure_map()
    services = facts |> Map.get("services", %{}) |> ensure_map()
    edge = facts |> Map.get("control_plane_edge", %{}) |> ensure_map()
    # B-840: `null` on a host that reports no archives at all. `ensure_map` leaves
    # it `%{}`, the scalars stay nil, and "we do not do this here" never becomes
    # "the offsite copy is gone".
    archives = facts |> Map.get("archives", %{}) |> ensure_map()
    # B-1004: `%{}` on a host that runs no pooler (the db voter). The scalars stay nil,
    # so "no pooler here" can never render as "a pooler with plenty of headroom".
    pgbouncer = facts |> Map.get("pgbouncer", %{}) |> ensure_map()
    # B-1063: `%{}` from a fusebox too old to report it. The scalars then stay
    # nil rather than false, so "this host cannot tell me" never renders as
    # "this host is up to date".
    updates = facts |> Map.get("updates", %{}) |> ensure_map()

    # B-1479/B-1478: the installed inventory, for hosts with no fusebox RPC.
    # `%{name => version}` exactly as Fusebox.HostPackages.inventory/0 shapes it,
    # so HostPackageScan's matching is identical whichever transport supplied it.
    packages = facts |> Map.get("packages", %{}) |> ensure_map()
    python_packages = facts |> Map.get("python_packages", %{}) |> ensure_map()

    # WITHOUT this the packages above are unscannable. `HostPackageScan` selects
    # the advisory feed by release (OVAL per codename, OSV by version_id) and
    # refuses rather than guessing, so a host reporting 589 packages and no
    # os_release is skipped entirely — reporting a great deal and being scanned
    # for none of it. Shipped exactly that way for one deploy: the attribute and
    # the accept list were added, this line was not, and the only symptom was an
    # empty `os_release` column that nothing complained about.
    #
    # B-2728: normalised at ingest to %{"name", "version_id", "codename"} so the
    # scan routes on the distro. An unresolvable report is kept as sent.
    os_release =
      case facts |> Map.get("os_release", %{}) |> ensure_map() do
        empty when map_size(empty) == 0 -> empty
        raw -> OpsCenter.Security.OsRelease.normalize_for_storage(raw)
      end

    HostFact.upsert_for_server(
      %{
        server_name: server_name,
        server_id: server.id,
        collected_at: collected_at(params),
        pools: pools,
        datasets: datasets,
        mounts: mounts,
        volumes: volumes,
        meili: meili,
        meili_recv: meili_recv,
        services: services,
        failed_units: failed_units(services),
        running_units: running_units(services),
        control_plane_edge: edge,
        edge_healthy: edge_healthy(edge),
        worst_pool_cap_pct: worst_pool_cap_pct(pools),
        meili_mount_pct: meili_mount_pct(mounts),
        meili_snapshot_count: int_field(meili, "snapshot_count"),
        meili_usedbysnapshots_bytes: int_field(meili, "usedbysnapshots_bytes"),
        meili_recv_snapshot_count: int_field(meili_recv, "snapshot_count"),
        meili_recv_newest_hwm: str_field(meili_recv, "newest_hwm"),
        archives: archives,
        newest_archive_name: str_field(archives, "newest_name"),
        newest_archive_at: timestamp_field(archives, "newest_at"),
        archives_error: str_field(archives, "error"),
        pgbouncer: pgbouncer,
        pgbouncer_client_pct: int_field(pgbouncer, "client_pct"),
        pgbouncer_clients: int_field(pgbouncer, "clients"),
        pgbouncer_max_client_conn: int_field(pgbouncer, "max_client_conn"),
        updates: updates,
        packages: packages,
        python_packages: python_packages,
        os_release: os_release,
        kernel_stale: bool_field(updates, "kernel_stale"),
        reboot_required: bool_field(updates, "reboot_required")
      },
      # authz: internal API (VerifyInternalToken); host agent has no user actor
      authorize?: false
    )
  end

  # ── derived scalars (the two failure classes, cheap to filter / alert) ──────

  # Worst (highest) pool capacity % across all pools.
  defp worst_pool_cap_pct(pools) do
    pools
    |> Enum.map(&int_field(&1, "cap_pct"))
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      caps -> Enum.max(caps)
    end
  end

  # B-698: lift the failed-unit names to a top-level array so a rule can filter
  # without walking the services map. Also folds in any WATCHED unit that is
  # loaded but not active — a unit that was stopped or masked reads `inactive`,
  # not `failed`, and is just as much an outage (a build host's dead haproxy cut every
  # VM on the host off the control plane for a week).
  defp failed_units(services) do
    explicitly_failed =
      services
      |> Map.get("failed_units", [])
      |> List.wrap()
      |> Enum.filter(&is_binary/1)

    not_active =
      services
      |> Map.get("units", %{})
      |> ensure_map()
      |> Enum.flat_map(fn
        {unit, state} when is_binary(unit) and is_binary(state) and state != "active" -> [unit]
        _ -> []
      end)

    (explicitly_failed ++ not_active)
    |> Enum.reject(&vm_lifecycle_unit?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # `fusebox-vm-<slug>-<hash>.service` is the systemd TRANSIENT unit fusebox uses
  # to run one Firecracker VM. Old ones routinely linger in `failed` after a swap
  # or a stop — a compute host was carrying six the day this shipped — so they are noise
  # here, not host-service failures: VM liveness is already modelled by
  # `replica_states` + the reconciler, and this rule is about the HOST services
  # that carry them. They stay in the raw `services` payload for forensics; they
  # are only excluded from the alerting array.
  defp vm_lifecycle_unit?(unit), do: String.starts_with?(unit, "fusebox-vm-")

  # B-836: the full running-service inventory, for default-deny on units. Lifted
  # to its own column so `UndeclaredUnit` reads a list rather than walking the
  # services map, mirroring `failed_units`.
  #
  # `fusebox-vm-*` transients are dropped here for the same reason as above: they
  # are VM lifecycle, already modelled by `replica_states` + the reconciler, and
  # a swap would otherwise make the fleet look full of undeclared services. They
  # remain in the raw `services` payload for forensics.
  #
  # Entries are normalised to string keys and the two fields we use, so a future
  # fusebox adding properties cannot silently widen what is stored.
  defp running_units(services) do
    services
    |> Map.get("running_units", [])
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"unit" => unit} = u when is_binary(unit) ->
        if vm_lifecycle_unit?(unit),
          do: [],
          else: [%{"unit" => unit, "fragment_path" => str_field(u, "fragment_path")}]

      _ ->
        []
    end)
  end

  # B-698 box 3. `nil` when the host reports no probe at all (an older fusebox,
  # or a host with no fc-bridge) — that is UNKNOWN, not broken, and must never
  # read as a failure or every pre-upgrade host would alert.
  defp edge_healthy(edge) when map_size(edge) == 0, do: nil

  defp edge_healthy(edge) do
    case Map.get(edge, "healthy") do
      b when is_boolean(b) -> b
      _ -> nil
    end
  end

  # The meili mount's fullness % (the 89%/98% surface).
  defp meili_mount_pct(mounts) do
    mounts
    |> Enum.find(fn m -> Map.get(m, "mount") == "/var/lib/meilisearch" end)
    |> case do
      nil -> nil
      m -> int_field(m, "pct")
    end
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp fetch_string(params, key) do
    case Map.get(params, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, "missing_or_blank:#{key}"}
    end
  end

  # B-822: a host that reports facts and is not in `servers` may register itself
  # — but ONLY if it explicitly says who it is.
  #
  # the db voter (PG replica, raft voter, host of every offsite backup) had no row, so
  # every fact it might have posted would 404 and its failing `db-backup.service`
  # stayed invisible for two weeks. Bootstrapping by hand does not scale and does
  # not survive a rebuild, so registration rides the reporting path (§1.4).
  #
  # Gated on an explicit `server` block rather than auto-creating from
  # `server_name` alone: a typo'd or stale name would otherwise conjure a phantom
  # host that then looks like real inventory. A reporter that means to register
  # says so and supplies its address; anything else still 404s exactly as before.
  # B-1189: upsert on EVERY declared report, not only the first sighting.
  #
  # This used to short-circuit the moment the host existed, which made
  # `register_self`'s `upsert_fields` dead code — its own comment promises that
  # "a re-registration refreshes address and class metadata", but no
  # re-registration could ever occur. Caught in production: after teaching the
  # reporter to send cpu/memory/disk, the db voter's row stayed nil, because the db voter
  # already existed and therefore never re-registered. The same staleness
  # applied to address and class all along; the hardware fields just made it
  # visible.
  #
  # Safe to run every report: `upsert_fields` is the allow-list of what a
  # reporter may refresh, and it pointedly excludes `status`, so this still
  # cannot undo an operator's drain.
  defp get_or_register_server(name, params) do
    case Map.get(params, "server") do
      %{} = decl ->
        case register_server(name, decl) do
          {:ok, server} ->
            {:ok, server}

          {:error, _} = err ->
            # A malformed block must never make a host we ALREADY know
            # unreachable — that would turn a reporter bug into a monitoring
            # blackout for a host that is otherwise reporting fine.
            case get_server(name) do
              {:ok, server} -> {:ok, server}
              _ -> err
            end
        end

      _ ->
        get_server(name)
    end
  end

  defp register_server(name, decl) do
    attrs = %{
      name: name,
      hostname: string_or(decl, "hostname", name),
      ip_address: string_or(decl, "ip_address", nil),
      wireguard_ip: string_or(decl, "wireguard_ip", nil),
      host_type: host_type_of(decl),
      metadata: decl |> Map.get("metadata", %{}) |> ensure_map(),
      # B-1189: hardware facts, so a self-registered host is not invisible to
      # capacity math. Optional — an older reporter that omits them registers
      # exactly as before, and nil simply keeps capacity :unknown (fail open)
      # rather than refusing the registration outright.
      cpu_count: int_or(decl, "cpu_count"),
      memory_gb: int_or(decl, "memory_gb"),
      disk_gb: int_or(decl, "disk_gb"),
      # A host posting facts right now is online. Only set on create — `status`
      # is excluded from register_self's upsert_fields, so this never overrides
      # an operator's later drain.
      status: :online
    }

    cond do
      is_nil(attrs.ip_address) ->
        {:error, "server block needs ip_address"}

      # B-3043 / B-1490: only a fusebox-backed `server` must be on the mesh. An
      # off-mesh `vm` (vm1/vm2) has no WireGuard address and registers with nil
      # — never a blank, which would win every `wireguard_ip || ip_address`.
      attrs.host_type == :server and is_nil(attrs.wireguard_ip) ->
        {:error, "server block with host_type server needs wireguard_ip"}

      true ->
        do_register(name, attrs)
    end
  end

  defp do_register(name, attrs) do
    # authz: internal API (VerifyInternalToken); host agent has no user actor
    case Server.register_self(attrs, authorize?: false) do
      {:ok, server} ->
        Logger.info("host_facts: registered server #{name} (B-822, host_type #{attrs.host_type})")
        {:ok, server}

      {:error, err} ->
        Logger.warning("host_facts: could not register #{name}: #{inspect(err)}")
        {:error, :server_not_found}
    end
  end

  # B-3043: the host-facts reporter is the AGENTLESS transport (B-822) — a
  # fusebox host reports through fusebox, not this endpoint — so an undeclared
  # type is `:vm`. An explicit "server" is honoured; anything else is `:vm`.
  defp host_type_of(decl) do
    case Map.get(decl, "host_type") do
      "server" -> :server
      _ -> :vm
    end
  end

  # B-1189: a reporter field that must be a positive integer or absent. Anything
  # else (a string, 0, a negative) resolves to nil rather than being coerced —
  # a wrong capacity number is worse than no capacity number, because nil fails
  # open and visibly reads as :unknown while a bogus one silently computes.
  defp int_or(decl, key) do
    case Map.get(decl, key) do
      n when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  defp string_or(map, key, default) do
    case Map.get(map, key) do
      v when is_binary(v) and v != "" -> v
      _ -> default
    end
  end

  defp get_server(name) do
    Server
    |> Ash.Query.filter(name == ^name)
    # authz: internal API (VerifyInternalToken); host agent has no user actor
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %Server{} = s} -> {:ok, s}
      _ -> {:error, :server_not_found}
    end
  end

  defp list_section(facts, key) do
    case Map.get(facts, key) do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end
  end

  defp ensure_map(m) when is_map(m), do: m
  defp ensure_map(_), do: %{}

  # Accept numbers as-is and numeric strings; anything else → nil.
  defp int_field(map, key) when is_map(map) do
    case Map.get(map, key) do
      n when is_integer(n) ->
        n

      n when is_float(n) ->
        trunc(n)

      s when is_binary(s) ->
        case Integer.parse(s) do
          {n, _} -> n
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp int_field(_, _), do: nil

  # B-833: hwms are ms-epoch STRINGS. Kept as strings (not parsed to integers)
  # because a pre-epoch snapshot name is still a legitimate value to display, and
  # coercing it would turn "unparseable" into nil — indistinguishable from
  # "never received anything", which is the confusion this ticket removed.
  defp str_field(map, key) when is_map(map) do
    case Map.get(map, key) do
      s when is_binary(s) -> s
      n when is_integer(n) -> Integer.to_string(n)
      _ -> nil
    end
  end

  # (catch-all removed: every caller passes a facts map, so the non-map shape
  # was unreachable — Elixir 1.20's type system verifies this)
  # B-1063. Only a real boolean counts. A missing key (fusebox too old to report
  # `updates`) stays nil, so "this host cannot tell me whether it needs a
  # reboot" is distinguishable from "this host says it does not".
  defp bool_field(map, key) when is_map(map) do
    case Map.get(map, key) do
      b when is_boolean(b) -> b
      _ -> nil
    end
  end

  # (catch-all removed: every caller passes a facts map, so the non-map shape
  # was unreachable — Elixir 1.20's type system verifies this)

  # B-840. An UNPARSEABLE timestamp becomes nil, i.e. "we do not know when the
  # newest archive was made" — which the rule treats as unknown, not as fine. The
  # host writes UTC ISO-8601; anything else is a bug worth surfacing as unknown
  # rather than silently coercing to a time that would look recent.
  defp timestamp_field(map, key) when is_map(map) do
    with s when is_binary(s) <- Map.get(map, key),
         {:ok, dt, _} <- DateTime.from_iso8601(s) do
      DateTime.truncate(dt, :second)
    else
      _ -> nil
    end
  end

  # (catch-all removed: every caller passes a facts map, so the non-map shape
  # was unreachable — Elixir 1.20's type system verifies this)

  defp collected_at(params) do
    with s when is_binary(s) <- Map.get(params, "collected_at"),
         {:ok, dt, _} <- DateTime.from_iso8601(s) do
      DateTime.truncate(dt, :second)
    else
      _ -> DateTime.truncate(DateTime.utc_now(), :second)
    end
  end
end

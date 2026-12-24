defmodule OpsCenterWeb.Api.HeartbeatController do
  @moduledoc """
  Receives self-reported heartbeats from running VMs.

  See `docs/future-architecture.md` for the broader model. Each VM running
  a project sends a heartbeat every ~10s with what it observes about
  itself. OpsCenter stores it in `ReplicaState`.

  Endpoint: `POST /api/internal/heartbeat`
  Auth: same `INTERNAL_API_TOKEN` bearer used by the build agent.

  Request body:

      {
        "project_slug": "ops_center",
        "server_name": "server4",
        "vm_name": "ops-center-v20260425173038",
        "observed_version": "<sha256 hex>",
        "observed_config_hash": "<sha256 hex>",
        "observed_ip": "172.20.1.18",
        "health": "ok" | "degraded" | "down",
        "cluster_peers": ["app@10.10.X.Y", ...]   // optional
      }

  Response: `{"status":"ok"}` on success.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.ControlPlane.Placements
  alias OpsCenter.ControlPlane.TokenLifecycle
  alias OpsCenter.Domain.CapabilityGrant
  alias OpsCenter.Domain.Metric
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.Server
  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @valid_health ~w(ok degraded down)

  def heartbeat(conn, params) do
    # B-734: heartbeat ingest runs on the dedicated control-plane pool.
    #
    # On 2026-07-26 a wedged schema_migrations lock let ~39 blocked sessions
    # exhaust the shared Ecto pool. Fleet heartbeats stopped for ~8 minutes,
    # so the reconciler's view of reality went stale for EVERY project, not
    # just the one at fault. B-011 already built the isolated pool for
    # exactly this, but only wired Reconciler.Loop, HAProxyDeriver,
    # ControlPlaneCleanup and PruneOrphanedIntents to it — the ingest path
    # that feeds them stayed on the shared pool.
    #
    # Safe to share the reconciler's pool at this volume: ~20 replicas
    # heartbeating every few seconds is a few requests/second of
    # millisecond-scale writes, far below a 5-connection pool. Revisit if
    # replica count grows by an order of magnitude — the failure mode to
    # avoid is making the control-plane pool the new bottleneck.
    OpsCenter.ControlPlane.activate_pool()

    with :ok <- enforce_grant_scope(conn, params),
         {:ok, project_slug} <- fetch_string(params, "project_slug"),
         {:ok, server_name} <- fetch_string(params, "server_name"),
         {:ok, vm_name} <- fetch_string(params, "vm_name"),
         {:ok, health_str} <- fetch_string(params, "health"),
         true <- health_str in @valid_health || {:error, "invalid health"},
         {:ok, project} <- get_project(project_slug),
         {:ok, server} <- get_server(server_name),
         :ok <- reject_phantom_placement(project, server_name, params),
         {:ok, replica} <- record(project, server, vm_name, health_str, params) do
      # B-170: host CPU/mem/disk arrive on the fusebox bare-metal heartbeat
      # (retiring the node_exporter → VictoriaMetrics pipeline). Persist them as
      # the per-server `Metric` rows DiskHigh + the dashboards already consume.
      # No-op for in-VM / per-VM heartbeats (they carry no host_* keys).
      _ = maybe_record_host_metrics(server, params)

      Broadcaster.broadcast(:replicas, %{
        event: :heartbeat,
        project_id: project.id,
        server_id: server.id,
        replica_id: replica.id
      })

      # Heartbeat-driven boot-token auto-disable: once every replica
      # for the project's desired_version is observed converged + healthy,
      # retire the boot token(s) so a leaked /run/ops/boot-token cannot
      # be replayed. Idempotent; failure is non-fatal.
      _ = TokenLifecycle.check(project.slug, project.id)

      # B-387: reflect the project's desired_version back so the in-VM
      # OpsCenter.Runtime.HeartbeatSender knows whether it is the OUTGOING replica and
      # can self-drain (a fact the guest observes — no ops_center→guest RPC,
      # manifest §1.1). Harmless for `:standard` projects (the guest may pause
      # heavy work a few seconds early; reaped on the normal timer regardless).
      #
      # B-639 (host-vacate keystone): also reflect a `drain` directive when this
      # VM's HOST is being vacated (`Server.status == :draining`, set by the
      # `Server.drain` action). This lets the guest drain WITHOUT a version change
      # — the missing signal that makes the existing `:draining` status (today only
      # read by GC jobs) actually quiesce a host's VMs so they can be moved/reaped.
      # Reuses the reflected-response channel; ops_center stays out of the cluster.
      # Inert for guests that don't yet honor it (they ignore the field).
      json(conn, %{
        status: "ok",
        desired_version: desired_version_for(project, server.name, params, conn),
        drain: host_draining?(server)
      })
    else
      {:error, {:grant_scope, _reason}} ->
        conn |> put_status(:forbidden) |> json(%{error: "forbidden"})

      {:error, %Ash.Error.Invalid{} = err} ->
        Logger.warning("heartbeat invalid: #{Exception.message(err)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "invalid_payload"})

      {:error, :project_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "project_not_found"})

      {:error, :server_not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "server_not_found"})

      {:error, :unknown_placement} ->
        # B-471: swallow (200) so the guest doesn't retry-storm; we simply don't
        # create a phantom replica_state for a placement that isn't real.
        json(conn, %{status: "ignored", reason: "unknown_placement"})

      {:error, msg} when is_binary(msg) ->
        conn |> put_status(:bad_request) |> json(%{error: msg})

      false ->
        conn |> put_status(:bad_request) |> json(%{error: "invalid_health"})

      other ->
        Logger.warning("heartbeat unexpected: #{inspect(other)}")
        conn |> put_status(:internal_server_error) |> json(%{error: "internal"})
    end
  end

  defp fetch_string(params, key) do
    case Map.get(params, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, "missing_or_blank:#{key}"}
    end
  end

  # B-1452: subject binding. When the request authenticated via a capability
  # grant (`conn.assigns[:internal_grant]`, bound by VerifyInternalToken),
  # the asserted identity must BE the grant's subject: controllers derive
  # project/server/placement from authentication, never from an asserted
  # request parameter. Legacy shared-bearer requests carry no grant and
  # pass through unchanged (dual-read migration window).
  defp enforce_grant_scope(conn, params) do
    case conn.assigns[:internal_grant] do
      nil ->
        :ok

      # B-39: fusebox's pump posts every local VM's heartbeat, so a host grant
      # may heartbeat any project, but only on its own server.
      %{grant_type: :host_observation} = grant ->
        if :heartbeat_write in (grant.capabilities || []) and is_binary(grant.server_name) and
             grant.server_name == params["server_name"] do
          :ok
        else
          Logger.warning(
            "heartbeat grant scope mismatch reason=host_grant_scope subject=#{grant.subject} " <>
              "asserted=#{params["project_slug"]}@#{params["server_name"]}"
          )

          {:error, {:grant_scope, :server_mismatch}}
        end

      grant ->
        requested_slug = params["project_slug"]
        requested_server = params["server_name"]

        reason =
          cond do
            grant.grant_type != :runtime_heartbeat ->
              :not_a_heartbeat_grant

            :heartbeat_write not in (grant.capabilities || []) ->
              :missing_capability

            grant.slug != requested_slug ->
              :project_mismatch

            grant.server_name != requested_server ->
              :server_mismatch

            normalize_placement(grant.placement_name) !=
                normalize_placement(params["placement_name"]) ->
              :placement_mismatch

            true ->
              :ok
          end

        case reason do
          :ok ->
            :ok

          reason ->
            # Audit telemetry with no bearer material — the subject label and
            # the asserted identity only.
            Logger.warning(
              "heartbeat grant scope mismatch reason=#{reason} subject=#{grant.subject} " <>
                "asserted=#{requested_slug}@#{requested_server}/#{normalize_placement(params["placement_name"])}"
            )

            {:error, {:grant_scope, reason}}
        end
    end
  end

  # "default", "" and nil are the same placement seat: guests with no
  # PLACEMENT_NAME in their env send "default" (the pump's default), and
  # default-placement grants store nil.
  defp normalize_placement(nil), do: ""
  defp normalize_placement(""), do: ""
  defp normalize_placement("default"), do: ""

  defp normalize_placement(name) when is_binary(name), do: String.trim(name)

  defp get_project(slug) do
    # authz: internal API, identity bound to the heartbeat grant (enforce_grant_scope)
    case Project.by_slug(slug, authorize?: false, not_found_error?: false) do
      {:ok, %Project{} = p} -> {:ok, p}
      _ -> {:error, :project_not_found}
    end
  end

  defp get_server(name) do
    require Ash.Query

    Server
    |> Ash.Query.filter(name == ^name)
    # authz: internal API, identity bound to the heartbeat grant (enforce_grant_scope)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %Server{} = s} -> {:ok, s}
      _ -> {:error, :server_not_found}
    end
  end

  # B-471: never create a ReplicaState row for a placement that isn't real.
  #
  # A heartbeat that omits `placement_name` defaults to "default" (§3.3). On a
  # COMPOSED project whose "default" (web) placement doesn't cover this server —
  # e.g. an old pre-B-492 guest on a build host, which only runs named
  # ingest/build/parse placements — that upsert created a phantom
  # `(project, server, "default")` ReplicaState row that nothing reaped and that
  # regenerated on every such heartbeat (the 2026-07-08 a build host ghost).
  #
  # Only heartbeats that OMIT `placement_name` are checked: the Fusebox pump
  # (B-407) and the current guest (B-492) always send the real one, so the hot
  # path pays no extra read. Fail-open: any lookup error accepts the heartbeat.
  defp reject_phantom_placement(project, server_name, params) do
    case Map.get(params, "placement_name") do
      name when is_binary(name) and name != "" ->
        :ok

      _ ->
        if composed_without_default_here?(project, server_name) do
          {:error, :unknown_placement}
        else
          :ok
        end
    end
  end

  # True only when the project has materialized placements (is composed) and none
  # of them is a "default" placement on `server_name` — i.e. a placement-less
  # heartbeat here would be a phantom. Fail-open (`false`) on any error.
  defp composed_without_default_here?(project, server_name) do
    # authz: internal API, identity bound to the heartbeat grant (enforce_grant_scope)
    case Placement.for_project!(project.id, authorize?: false) do
      [] ->
        false

      placements ->
        not Enum.any?(placements, &(&1.server_name == server_name and &1.name == "default"))
    end
  rescue
    _ -> false
  end

  @doc """
  B-639: is this VM's host being vacated? True iff `Server.status == :draining`
  (set by the `Server.drain` action). Reflected as the `drain` heartbeat directive
  so a guest self-drains even though its version matches — the signal that turns
  the existing `:draining` status into an actual host quiesce. Public for testing.
  """
  def host_draining?(%{status: :draining}), do: true
  def host_draining?(_server), do: false

  # B-387: the project's current desired artifact hash, reflected in the
  # heartbeat response for in-VM self-drain. One indexed read_one per heartbeat;
  # nil when there's no intent row yet (the guest then never drains — fail-safe).
  #
  # B-1464 (CP-04): the version is resolved through
  # `Placements.effective_intent/4` — the SAME resolver the reconciler uses —
  # so a pinned placement is told ITS pin, never the project's global version
  # (a pinned placement told the global version would start draining while the
  # reconciler correctly considers it converged). Identity: the authenticated
  # grant's subject when present (B-1452), else the validated request params.
  # The B-639 host-drain directive is separate and unaffected.
  defp desired_version_for(%Project{} = project, server_name, params, conn) do
    require Ash.Query

    intent =
      ProjectIntent
      |> Ash.Query.filter(project_id == ^project.id)
      # authz: internal API, identity bound to the heartbeat grant (enforce_grant_scope)
      |> Ash.read_one(authorize?: false)
      |> case do
        {:ok, %ProjectIntent{} = intent} -> intent
        _ -> nil
      end

    case Placements.effective_intent(
           project,
           server_name,
           reflected_placement(params, conn),
           intent
         ) do
      %{desired_version: dv} -> dv
      _ -> nil
    end
  end

  defp reflected_placement(params, conn) do
    from_grant =
      case conn.assigns[:internal_grant] do
        %CapabilityGrant{} = grant ->
          if is_binary(grant.placement_name) and grant.placement_name != "",
            do: grant.placement_name,
            else: "default"

        _ ->
          nil
      end

    from_grant || param_placement(params)
  end

  defp param_placement(params) do
    case params["placement_name"] do
      name when is_binary(name) and name != "" -> String.trim(name)
      _ -> "default"
    end
  end

  defp record(project, server, vm_name, health_str, params) do
    # `observed_version` / `observed_config_hash` are owned by Fusebox:
    # it derives `observed_version` from the running VM's image path and
    # `observed_config_hash` from `/etc/firecracker/<slug>.env` (the file
    # apply_config writes). The in-VM heartbeat omits these keys
    # entirely. We must NOT clobber the Fusebox-supplied values with a
    # nil from a heartbeat that didn't include them — only carry the
    # field through when it's present.
    #
    # `vm_name` is also owned by Fusebox (firecracker VM name format:
    # `<slug-with-hyphens>-<12-char-hash>`). The in-VM HeartbeatSender
    # sends the BEAM node name (`release@ip`) which is NOT the correct
    # identifier for VM management. Only update vm_name when the
    # heartbeat includes `observed_version` — that's the reliable signal
    # the heartbeat is from Fusebox's HeartbeatPump (per manifest §3.3).
    fusebox_heartbeat? = Map.get(params, "observed_version") not in [nil, ""]
    observed_version = Map.get(params, "observed_version")

    # B-015 identity-divergence gate: for Fusebox heartbeats, compare
    # the artifact hex embedded in vm_name vs the observed_version prefix.
    # If they disagree, the VM is running a different image than Fusebox
    # believes — override health to :divergent so the reconciler triggers
    # a fresh swap rather than treating the replica as healthy.
    effective_health =
      if fusebox_heartbeat? and identity_divergent?(vm_name, observed_version) do
        Logger.warning(
          "HeartbeatController: identity divergence project=#{project.slug} server=#{server.name} " <>
            "vm_name=#{vm_name} observed_version=#{String.slice(observed_version || "", 0, 12)}"
        )

        :divergent
      else
        String.to_existing_atom(health_str)
      end

    base = %{
      project_id: project.id,
      server_id: server.id,
      health: effective_health,
      last_heartbeat_at: DateTime.utc_now(),
      metadata: Map.get(params, "metadata", %{})
    }

    attrs =
      base
      # B-396 (manifest §5.1 #32d): the placement label that distinguishes
      # co-located same-slug VMs on one host. Fusebox (B-407) sends it on the
      # per-VM pump heartbeat; absent → the ReplicaState attribute default
      # "default", so single-VM projects stay byte-identical (one row per
      # (project, server)). It is part of the upsert identity, so it must be on
      # the changeset for the conflict target to resolve.
      |> maybe_put(:placement_name, params, "placement_name")
      |> then_if(fusebox_heartbeat?, :vm_name, vm_name)
      # In-VM heartbeat carries BEAM node name as `vm_name` param;
      # store it separately so the B-015 gate can compare hexes next tick.
      |> then_if(not fusebox_heartbeat?, :beam_node_name, vm_name)
      # B-284: stamp the in-VM-only heartbeat clock so the reconciler can tell a
      # live app from a Fusebox pump that merely sees the VM process up. Only on
      # in-VM heartbeats — the pump must never write this field.
      |> then_if(not fusebox_heartbeat?, :app_last_heartbeat_at, DateTime.utc_now())
      # B-982: the mirror of the line above. `app_last_heartbeat_at` is written
      # ONLY by the guest, whose POST is pinned by `/etc/hosts` to its own
      # host's HAProxy — so one dead backend silences every app on the host at
      # once, and the reconciler read that silence as six dead applications on
      # 2026-08-07. `app_probe` is written ONLY by the Fusebox pump, which
      # measured it straight down the fc-bridge and posts it over the B-142
      # bypass. Two writers, two disjoint fields, two independent paths.
      #
      # The timestamp is stamped HERE rather than sent, so it is one clock (the
      # control plane's) and not four host clocks. Fusebox omits `app_probe`
      # entirely once its own reading ages out, so an absent key leaves both
      # fields alone and the stored attestation simply gets old — which is what
      # makes a wedged prober fail towards today's behaviour.
      |> maybe_put_app_probe(fusebox_heartbeat?, params)
      |> maybe_put(:observed_version, params, "observed_version")
      |> maybe_put(:observed_config_hash, params, "observed_config_hash")
      |> maybe_put(:observed_ip, params, "observed_ip")
      # B-052: in-VM resource telemetry. Only the in-VM HeartbeatSender
      # includes these; Fusebox.HeartbeatPump omits them (can't see inside
      # the VM filesystem). maybe_put guards prevent clobbering from
      # absent/nil values.
      |> maybe_put_int(:disk_used_mb, params, "disk_used_mb")
      |> maybe_put_int(:disk_total_mb, params, "disk_total_mb")
      |> maybe_put_int(:mem_used_mb, params, "mem_used_mb")
      |> maybe_put_int(:mem_total_mb, params, "mem_total_mb")
      # B-149: guest MemAvailable from the in-VM sender. Absent on older
      # ops_center_runtime versions → don't clobber.
      |> maybe_put_int(:mem_available_mb, params, "mem_available_mb")
      # B-103: pending-migration count from the in-VM sender. Absent on
      # old ops_center_runtime versions / non-Ecto apps → don't clobber.
      |> maybe_put_int(:migrations_pending, params, "migrations_pending")
      # B-387: in-VM self-drain status. The in-VM sender always sends `draining`
      # (true/false) and `drain_safe` only WHILE draining; the Fusebox pump + a
      # non-draining VM omit `drain_safe`, so maybe_put_bool never clobbers the
      # outgoing VM's signal on the single per-(project,server) row.
      |> maybe_put_bool(:draining, params, "draining")
      |> maybe_put_bool(:drain_safe, params, "drain_safe")
      # B-117: host-side cgroup VM telemetry. Only Fusebox.HeartbeatPump sends
      # these (read from the VM's firecracker.slice cgroup); the in-VM sender
      # omits them. maybe_put_int guards prevent an in-VM heartbeat from
      # clobbering the Fusebox-supplied values with nil.
      |> maybe_put_int(:cgroup_mem_used_mb, params, "cgroup_mem_used_mb")
      |> maybe_put_int(:cgroup_mem_limit_mb, params, "cgroup_mem_limit_mb")
      |> maybe_put_int(:cgroup_mem_peak_mb, params, "cgroup_mem_peak_mb")
      |> maybe_put_int(:cgroup_mem_anon_mb, params, "cgroup_mem_anon_mb")
      |> maybe_put_int(:cgroup_mem_file_mb, params, "cgroup_mem_file_mb")
      |> maybe_put_int(:cgroup_cpu_usage_usec, params, "cgroup_cpu_usage_usec")
      |> maybe_put_int(:cgroup_io_read_bytes, params, "cgroup_io_read_bytes")
      |> maybe_put_int(:cgroup_io_write_bytes, params, "cgroup_io_write_bytes")
      # B-117 Phase 2.5: PSI pressure (floats) + oom_kill (int).
      |> maybe_put_float(:psi_cpu_some_avg10, params, "psi_cpu_some_avg10")
      |> maybe_put_float(:psi_mem_some_avg10, params, "psi_mem_some_avg10")
      |> maybe_put_float(:psi_io_some_avg10, params, "psi_io_some_avg10")
      |> maybe_put_int(:cgroup_oom_kill, params, "cgroup_oom_kill")
      # B-608: in-VM liveness verdict. Only the in-VM HeartbeatSender sends these
      # (the Fusebox pump omits them → maybe_put never clobbers). Observe-only.
      |> maybe_put(:app_status, params, "app_status")
      |> maybe_put_map(:liveness, params, "liveness")
      # B-656: un-durable staged bytes (in-VM only, like app_status). The
      # DiskPressureConverger gates a recycle on 0 so it never loses un-flushed data.
      |> maybe_put_int(:undurable_bytes, params, "undurable_bytes")

    result =
      ReplicaState
      |> Ash.Changeset.for_create(:record_heartbeat, attrs)
      # authz: internal API, identity bound to the heartbeat grant (enforce_grant_scope)
      |> Ash.create(authorize?: false)

    with {:ok, replica} <- result,
         peers when is_list(peers) and peers != [] <- Map.get(params, "cluster_peers"),
         true <- replica.cluster_peers != peers do
      replica
      |> Ash.Changeset.for_update(:update_cluster_peers, %{cluster_peers: peers})
      # authz: internal API, identity bound to the heartbeat grant (enforce_grant_scope)
      |> Ash.update(authorize?: false)
    else
      _ -> result
    end
  end

  # Extract the 12-char artifact hex from a Fusebox VM name.
  # vm_name format: `<slug-with-hyphens>-<12-hex>` e.g. `ops-center-0efe0014c623`
  # Bare-metal projects (e.g. fusebox) use `fusebox@<host>` — not hex — and
  # are excluded by the hex-only check below.
  defp extract_vm_hex(nil), do: nil

  defp extract_vm_hex(name) do
    suffix = name |> String.split("-") |> List.last()

    if is_binary(suffix) and byte_size(suffix) >= 12 and
         String.match?(suffix, ~r/^[0-9a-f]{12,}/) do
      suffix
    end
  end

  # Returns true when the hex embedded in vm_name doesn't match the
  # first 12 chars of observed_version. Both must be present for a
  # mismatch to be declared — absent data is not divergence.
  defp identity_divergent?(vm_name, observed_version) do
    vm_hex = extract_vm_hex(vm_name)
    artifact_hex = observed_version && String.slice(observed_version, 0, 12)

    case {vm_hex, artifact_hex} do
      {h, h} when is_binary(h) -> false
      {nil, _} -> false
      {_, nil} -> false
      _ -> true
    end
  end

  defp then_if(map, true, key, value), do: Map.put(map, key, value)
  defp then_if(map, false, _key, _value), do: map

  # Carry `key` through from `params` only when the param is present.
  # `nil` is treated as "absent" because senders that have no source-of-truth
  # for the field should omit it, not signal "clear it".
  defp maybe_put(map, attr_key, params, param_key) do
    case Map.get(params, param_key) do
      nil -> map
      "" -> map
      v -> Map.put(map, attr_key, v)
    end
  end

  # B-982: the host-side app-liveness attestation, and its ingestion timestamp,
  # written together or not at all.
  #
  # Enforced single writer: the Fusebox pump. A payload without
  # `observed_version` is an in-VM heartbeat (manifest §3.3, same test the whole
  # controller uses), and the guest must never be able to attest to its own
  # reachability — the entire value of this field is that it was measured from
  # OUTSIDE the VM, over a path the guest's own heartbeat cannot use.
  #
  # Only the recognised statuses are stored, so a malformed or hostile payload
  # cannot land an arbitrary string in a field the reconciler reads. Anything
  # else, or an absent key, leaves BOTH fields untouched: the stored attestation
  # keeps its old timestamp, ages past the reconciler's recency bound, and stops
  # counting. Falling silent is the safe direction here.
  @app_probe_statuses ~w(ok http_error unreachable no_ip)

  defp maybe_put_app_probe(map, false, _params), do: map

  defp maybe_put_app_probe(map, true, params) do
    case Map.get(params, "app_probe") do
      v when v in @app_probe_statuses ->
        map
        |> Map.put(:app_probe_status, v)
        |> Map.put(:app_probe_at, DateTime.utc_now())

      _ ->
        map
    end
  end

  # B-052: like maybe_put but coerces the value to integer. Heartbeat
  # payloads may arrive with integer values (Elixir) or float-wrapped
  # (Go/Python). Accept numeric types and truncate to integer.
  defp maybe_put_int(map, attr_key, params, param_key) do
    case Map.get(params, param_key) do
      nil -> map
      "" -> map
      v when is_integer(v) -> Map.put(map, attr_key, v)
      v when is_float(v) -> Map.put(map, attr_key, trunc(v))
      # (the old `is_number` clause was redundant: integer and float above
      # already match every number — Elixir 1.20's type system flags it)
      _ -> map
    end
  end

  # B-387: like maybe_put but for booleans. Writes `true` OR `false` when the key
  # is a present boolean (a draining VM legitimately reports `drain_safe: false`
  # until idle); absent/nil/non-bool never clobbers.
  defp maybe_put_bool(map, attr_key, params, param_key) do
    case Map.get(params, param_key) do
      v when is_boolean(v) -> Map.put(map, attr_key, v)
      _ -> map
    end
  end

  # B-608: like maybe_put but only for a map value (the liveness detail blob).
  # A non-map (absent/nil/garbage) never clobbers.
  defp maybe_put_map(map, attr_key, params, param_key) do
    case Map.get(params, param_key) do
      v when is_map(v) -> Map.put(map, attr_key, v)
      _ -> map
    end
  end

  # B-117 Phase 2.5: like maybe_put_int but preserves the float (PSI avg10 is a
  # percentage with decimals). Accepts int or float; absent/nil never clobbers.
  defp maybe_put_float(map, attr_key, params, param_key) do
    case Map.get(params, param_key) do
      nil -> map
      "" -> map
      v when is_float(v) -> Map.put(map, attr_key, v)
      v when is_integer(v) -> Map.put(map, attr_key, v * 1.0)
      _ -> map
    end
  end

  # B-170: persist host CPU/mem/disk carried on the fusebox bare-metal
  # heartbeat as the per-server `Metric` rows (`:cpu`/`:memory`/`:disk`, unit %)
  # that `DiskHigh` + the dashboards read, and re-emit the `:metrics` broadcast
  # + `[:ops_center, :metrics, :collected]` telemetry the old `MetricsCollector`
  # Oban job produced. Fusebox is the single writer of host-charged facts
  # (manifest §1.4); this replaces the node_exporter → vmagent →
  # VictoriaMetrics pipeline. Best-effort and non-fatal — a failure here must
  # never reject a heartbeat. A heartbeat with no `host_*` keys is a no-op.
  defp maybe_record_host_metrics(server, params) do
    present =
      %{}
      |> put_num(:cpu, params, "host_cpu_pct")
      |> put_num(:memory, params, "host_mem_pct")
      |> put_num(:disk, params, "host_disk_pct")
      # B-591: swap % rides the same %-unit path (99% swap on both serving
      # hosts was invisible pre-B-591).
      |> put_num(:swap, params, "host_swap_pct")

    # B-591: load average is not a percentage — persist as :load rows carrying
    # the window (1/5/15 min) in a label, unit "".
    load = load_metrics(params)

    if present == %{} and load == [] do
      :ok
    else
      now = DateTime.truncate(DateTime.utc_now(), :second)

      # B-2567: persist at most once a minute per server. fusebox heartbeats
      # every 10 s, and writing 8 rows on each made `metrics` 2.9 GB at 30 days
      # (~208k rows a day for 4 hosts) while nothing reads finer than a minute.
      # The live broadcast below still goes out on every heartbeat.
      if persist_host_metrics?(server), do: write_host_metrics(server, present, load, now)

      Broadcaster.broadcast(
        :metrics,
        server.id,
        Map.merge(present, %{server_id: server.id, collected_at: now})
      )

      :telemetry.execute(
        [:ops_center, :metrics, :collected],
        present,
        %{server_id: server.id, hostname: server.hostname, source: "fusebox_heartbeat"}
      )

      :ok
    end
  rescue
    e ->
      Logger.warning("host metrics persist failed: #{inspect(e)}")
      :ok
  end

  @host_metrics_every_ms 60_000

  defp persist_host_metrics?(server) do
    match?(
      {:allow, _},
      OpsCenter.RateLimiter.hit("host-metrics:#{server.id}", @host_metrics_every_ms, 1)
    )
  end

  defp write_host_metrics(server, present, load, now) do
    Enum.each(present, fn {type, value} ->
      Metric.create(
        %{
          server_id: server.id,
          metric_type: type,
          value: value,
          unit: "%",
          recorded_at: now,
          labels: %{"source" => "fusebox_heartbeat"}
        },
        # authz: internal API, identity bound to the heartbeat grant (enforce_grant_scope)
        authorize?: false
      )
    end)

    Enum.each(load, fn {window, value} ->
      Metric.create(
        %{
          server_id: server.id,
          metric_type: :load,
          value: value,
          unit: "",
          recorded_at: now,
          labels: %{"source" => "fusebox_heartbeat", "window" => window}
        },
        # authz: internal API, identity bound to the heartbeat grant (enforce_grant_scope)
        authorize?: false
      )
    end)
  end

  # B-591: pull the three load-average windows the pump sends into
  # `[{"1", f}, {"5", f}, {"15", f}]`, omitting any that are absent/non-numeric.
  defp load_metrics(params) do
    Enum.flat_map([{"1", "host_load1"}, {"5", "host_load5"}, {"15", "host_load15"}], fn {window, key} ->
      case Map.get(params, key) do
        v when is_number(v) -> [{window, v * 1.0}]
        _ -> []
      end
    end)
  end

  # Coerce a numeric heartbeat field to float; absent/non-numeric → omitted.
  defp put_num(map, key, params, param_key) do
    case Map.get(params, param_key) do
      v when is_number(v) -> Map.put(map, key, v * 1.0)
      _ -> map
    end
  end
end

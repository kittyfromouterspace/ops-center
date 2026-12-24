defmodule OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox do
  @moduledoc """
  Fusebox-backed `Reconciler.Actuator`.

  Bridges reconciler decisions to the Fusebox host daemon via Erlang RPC.
  This is the side-effecting half of the control loop: when the Loop
  reaches `:apply_version` or `:apply_config` in authoritative mode, it
  invokes one of these callbacks, which in turn calls into Fusebox over
  the management VXLAN BEAM cluster.

  ## Planned Fusebox API surface

  These functions don't exist on the Fusebox side yet — implementing them
  is a parallel work track in the `fusebox/` repo. The signatures below
  are the contract the actuator commits to:

      Fusebox.ControlPlane.apply_version(project_slug, artifact_hash,
                                         config_hash, opts)
        :: :ok | {:error, term}

      Fusebox.ControlPlane.apply_config(project_slug, config_hash, opts)
        :: :ok | {:error, term}

  `opts` is a keyword list with at minimum `:replica_servers` (the full
  set of servers this project lives on, so Fusebox can reason about
  cluster topology) and `:source_ref` (git SHA, for audit logging). Both
  callbacks must be idempotent: a second call with the same arguments
  on a converged replica is a no-op that returns `:ok`.

  ## Pre-flight gates

  Before touching the network, we refuse the call locally if:

    * the artifact for `apply_version` is not yet `:ready`
      (`{:error, :artifact_not_ready}`),
    * the artifact's `present_on_servers` list does not include the
      target server's `name` — the artifact file isn't on disk where it
      needs to be (`{:error, :artifact_not_present}`),
    * `Node.ping/1` to the target Fusebox node returns `:pang`
      (`{:error, :node_unreachable}`).

  Pre-flight failures return immediately. The reconciler retries on the
  next tick — there is no in-actuator retry loop. Idempotence is the
  whole point of the model.

  ## Timeouts

  RPC calls bound their wait so the singleton Loop can never hang:

    * `apply_version` — 5 minutes (heavy: copy + boot a fresh VM).
    * `apply_config` — 5 minutes. It must EXCEED Fusebox's own internal budget
      for the same call; see the constant for why 60s could not.

  An RPC timeout returns `{:error, :timeout}`. The reconciler decides
  what to do next.

  ## Outcome translation

      :ok                       → :ok
      {:error, reason}          → {:error, reason}
      {:badrpc, reason}         → {:error, {:rpc, reason}}
      anything else             → {:error, {:unexpected, other}}

  See `docs/future-architecture.md` for the larger design context.
  """

  @behaviour OpsCenter.ControlPlane.Reconciler.Actuator

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.HostCapacity
  alias OpsCenter.ControlPlane.NetworkPoolPlanner
  alias OpsCenter.ControlPlane.Placements
  alias OpsCenter.ControlPlane.Secrets
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Topology

  require Ash.Query
  require Logger

  # 5 minutes — boot + copy_release + migrate + health_check window.
  @timeout_apply_version 300_000

  # B-871: was 60_000, described as "light: env regen + restart". It is not
  # light, and 60s was shorter than the callee's own worst case — so a slow
  # restart timed out here *by construction*:
  #
  #   Fusebox.ControlPlane.apply_config takes @apply_config_lock_timeout_ms
  #   (120s) to even acquire the control-plane lock, then runs write_env +
  #   restart_vm + health_check, where health_check alone budgets 60s.
  #
  # A caller timeout below the callee's ceiling cannot distinguish "the restart
  # failed" from "the restart is still running", which is the ambiguity that
  # produced the B-871 livelock: apply_config reported :timeout while the work
  # completed anyway, the reconciler recorded a failure, then saw the resulting
  # env file and declared convergence — alternating between the two on
  # example_app/ingest on 2026-08-02.
  #
  # 5 minutes clears fusebox's 120s lock + 60s health budget with room for a
  # heavyweight guest (a 16 GB BEAM does not restart in a minute), while staying
  # bounded so the singleton Loop can never hang. This does NOT on its own make
  # the apply atomic — that is the reversible env write in fusebox — it removes
  # the manufactured ambiguity.
  @timeout_apply_config 300_000
  # B-339: staging a boot token on a running VM is one SSH write, done right
  # before apply_config's restart. Same budget as BootTokenRefresher's push.
  @timeout_push_boot_token 15_000

  # 90 seconds — write_env + inject_image + start_vm + start_app for
  # phase 1 of the phased swap. Tighter than @timeout_apply_version
  # because no health check / haproxy wiring happens here.
  @timeout_swap_start 90_000

  # 10 seconds — single HTTP /health probe.
  @timeout_swap_health 10_000

  # 30 seconds — stop_vm via systemd scope.
  @timeout_swap_reap 30_000

  # 10 seconds — haproxy_converge: reload + verify backend IP in services.d.
  @timeout_haproxy_converge 10_000

  # 5 seconds — vm_running? host-truth read (registry lookup, cheap).
  @timeout_vm_running 5_000

  # B-977 — the post-converge HAProxy-truth read (one runtime-socket
  # `show servers state` / one VM IP lookup). Cheap; bounded so the singleton
  # Loop can never hang on a wedged socket.
  @timeout_haproxy_read 5_000

  # B-977 — how long `swap_wait_haproxy` waits for THIS host's HAProxy to report
  # the new address UP after a successful converge. A `set server addr` resets
  # the slot's health check, so the slot is legitimately DOWN for ~rise×inter
  # (~5-10s at the `interval: 5s` this converge registers). Anything past that is
  # not "still rising", it is "the converge did not land" — and the phase must
  # stay put so the OLD VM keeps serving. Bounded well under the 180s actuation
  # transaction; the Loop retries on the next tick either way.
  @haproxy_verify_budget_ms 15_000
  @haproxy_verify_poll_ms 1_000

  @rpc_module Fusebox.ControlPlane

  # B-977 — the fusebox modules the HAProxy-truth read goes through. Both are
  # already RPC'd from this repo elsewhere (`Fusebox.HAProxyRuntime.exec/1`,
  # `Fusebox.HAProxy.register_service/1`), so no fusebox change is owed for the
  # verification to work against the deployed daemon.
  @haproxy_runtime_module Fusebox.HAProxyRuntime
  @vm_module Fusebox.VM

  @impl true
  def apply_version(%{project: project} = ctx) do
    case project.deploy_strategy do
      :bare_metal -> apply_version_bare_metal(ctx)
      _ -> apply_version_vm(ctx)
    end
  end

  defp apply_version_vm(%{project: project, server: server, intent: intent, artifact: artifact, decision: decision} = ctx) do
    Logger.info(
      "Actuators.Fusebox apply_version project=#{slug(project)} server=#{name(server)} desired=#{short(decision.desired_version)}"
    )

    with :ok <- check_artifact_ready(artifact),
         :ok <- ensure_artifact_present(with_reuse_presence(artifact, project), server, []),
         {:ok, node} <- resolve_node(server),
         :ok <- check_node_reachable(node),
         {:ok, opts} <- deploy_opts(project, server, intent, placement_name(ctx)) do
      # B-183: snapshot the PG dataset on the leader BEFORE this apply triggers
      # the in-VM migrate, so a bad migration has a one-command `zfs rollback`
      # (B-103 only detects lag). Best-effort + non-blocking — see the helper.
      _ = snapshot_pg_before_migrate(project, decision.desired_version)

      args = [
        project.slug,
        decision.desired_version,
        decision.desired_config_hash,
        opts
      ]

      log_rpc(:apply_version, node, project, server)

      node
      |> rpc_call(@rpc_module, :apply_version, args, @timeout_apply_version)
      |> log_outcome(:apply_version, project, server)
    else
      {:error, reason} = err ->
        Logger.warning(
          "Actuators.Fusebox apply_version pre-flight failed project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)}"
        )

        err
    end
  end

  # Bare-metal apply_version branch — for projects (notably Fusebox
  # itself) that run as a systemd service on the bare-metal host
  # rather than inside a Firecracker VM. The legacy VM-swap path
  # (`Fusebox.ControlPlane.apply_version`) cannot deploy these
  # because there's no VM to swap.
  #
  # Single RPC into `Fusebox.ControlPlane.apply_version_bare_metal/3`
  # (running on the local Fusebox host). That function:
  #   1. Resolves the content-addressed tarball at
  #      /var/lib/firecracker/artifacts/<slug>/<hash>.tar.gz.
  #   2. Distributes to peers in :replica_servers (parallel).
  #   3. Self-deploys last (delayed systemd-run lets the RPC return
  #      before BEAM dies for slug == "fusebox").
  #
  # Returns :ok once restarts are scheduled. Convergence is verified
  # by the next reconciler tick via heartbeat. The `:bare_metal_in_flight`
  # cool-down (set by `last_apply_attempted_at` in Reconciler.Loop)
  # suppresses re-firing for ~90s.
  #
  # Pre-flight checks: artifact :ready (BuildArtifact row), present_on
  # current server (so the tarball is on disk), Fusebox node reachable.
  # Cross-server distribution to other replica_servers is handled
  # *inside* `apply_version_bare_metal` via parallel RPC, NOT through
  # the actuator's legacy `dispatch_distribution` (which expects ext4).
  defp apply_version_bare_metal(%{
         project: project,
         server: server,
         intent: intent,
         artifact: artifact,
         decision: decision
       }) do
    Logger.info(
      "Actuators.Fusebox apply_version_bare_metal project=#{slug(project)} server=#{name(server)} desired=#{short(decision.desired_version)}"
    )

    with :ok <- check_artifact_ready(artifact),
         :ok <- ensure_artifact_present(artifact, server, extension: "tar.gz"),
         {:ok, node} <- resolve_node(server),
         :ok <- check_node_reachable(node) do
      args = [
        project.slug,
        decision.desired_version,
        bare_metal_opts(intent)
      ]

      log_rpc(:apply_version_bare_metal, node, project, server)

      node
      |> rpc_call(@rpc_module, :apply_version_bare_metal, args, @timeout_apply_version)
      |> log_outcome(:apply_version_bare_metal, project, server)
    else
      {:error, reason} = err ->
        Logger.warning(
          "Actuators.Fusebox apply_version_bare_metal pre-flight failed project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)}"
        )

        err
    end
  end

  defp bare_metal_opts(intent) do
    [
      replica_servers: replica_servers(intent),
      source_ref: source_ref(intent)
    ]
  end

  # Build deploy opts for the phased swap path. Normally adds
  # `stop_existing: false` so Fusebox keeps the old VM alive until the
  # swap reaches `swap_reap_old` (zero-downtime, new-beside-old).
  #
  # EXCEPTION — sidecar placements (B-057): a placement that declares a
  # `sidecar_path` holds a single RW volume (build_agent's build cache,
  # example_app's ingest/build/parse/compute scratch) that CANNOT be attached
  # to two VMs at once. Keeping the old VM alive (`stop_existing: false`)
  # would double-mount that ext4 across the old+new VMs → corruption (the
  # 2026-06-03 "corrupt sidecar" class).
  # For these, fall back to RECREATE semantics: `stop_existing: true`, so
  # `start_vm_for_version` stops the old VM (releasing the sidecar) before
  # the new VM attaches it. `maybe_stop_other_vms` runs before `start_vm`
  # in Fusebox, so the handoff is serialized. The later `swap_reap_old`
  # phase becomes an idempotent no-op (old already gone). Brief downtime
  # is unavoidable + acceptable for a singleton, non-serving VM.
  defp swap_deploy_opts(project, server, intent, placement_name) do
    with {:ok, opts} <- deploy_opts(project, server, intent, placement_name) do
      # B-872: resolve through the SAME placement-aware lookup that decides which
      # drive gets attached (`sidecar_drive_for(res)` in deploy_opts/6). Reading
      # `project.sidecar_path` here instead is what let a composed placement
      # attach a zvol it was never serialized against.
      effective = Placements.resources(project, server.name, placement_name)

      # B-1187: the sidecar rule is not the only reason a swap must stop first —
      # the host also has to physically hold both generations. Nothing checked
      # that until now; the fleet was protected only by the coincidence that
      # every placement big enough to matter also carries a sidecar. Shadow by
      # default, so the verdict is logged and observable before it can turn a
      # working blue-green swap into a recreate (see HostCapacity).
      stop_first? =
        recreate_swap?(effective) or
          HostCapacity.force_stop_first?(project, server, placement_name)

      {:ok, opts ++ [stop_existing: stop_first?]}
    end
  end

  @doc """
  B-057: whether a swap must use RECREATE semantics (stop the old VM before
  starting the new) rather than the default new-beside-old phased swap. True iff
  THIS PLACEMENT resolves to a `sidecar_path` — a single RW volume that can't be
  attached to two VMs at once.

  B-872: pass the PLACEMENT-RESOLVED attrs (`Placements.resources/3`), not the
  bare Project. `swap_deploy_opts/4` used to call this with `project`, whose
  `sidecar_path` is nil for a project that declares its sidecars per composition
  entry — as example_app does for ingest/build/parse/compute. Those placements
  therefore got `stop_existing: false` and ran an ordinary blue-green swap, while
  `sidecar_drive_for(res)` in `deploy_opts/6` (already placement-aware) happily
  attached the same zvol to the new VM. Both VMs then held it mounted from
  `:swap_start_new` until `:swap_reap_old` five phases later — across a health
  check, an HAProxy converge and a drain. That co-mount corrupted the example_app
  ingest scratch on 2026-08-01: 621 ext4 errors, dirents pointing at freed
  inodes, and an rsync that walked into them and aborted silently mid-directory.
  The drive lookup and the stop-first decision MUST read the same source, or the
  guard serializes a volume nobody attached and misses the one they did.

  Stays a pure predicate over anything carrying `:sidecar_path` (a Project or a
  `Placements.resources/3` map), so the policy is unit-testable without the heavy
  `deploy_opts/3` context.
  """
  def recreate_swap?(attrs), do: sidecar_drive_for(attrs) != nil

  # B-407/B-409: the placement label from the reconciler ctx (Loop.build_actuator_ctx
  # threads it), defaulting to the "default" sentinel — so vm_name / env_file / IP /
  # cluster_ip materialize per-placement for a co-located VM and byte-identical
  # for a single-placement project.
  defp placement_name(ctx), do: Map.get(ctx, :placement_name) || "default"

  defp deploy_opts(project, server, intent, placement_name) do
    vm_name = predicted_vm_name(project.slug, intent.desired_version, placement_name)
    artifact_hash = intent.desired_version

    with {:ok, vm_ip} <- resolve_vm_ip(project, server, artifact_hash, placement_name) do
      {:ok, deploy_opts(project, server, intent, placement_name, vm_name, vm_ip)}
    end
  end

  @doc """
  B-463: resolve the guest fc-bridge IP — pool → static `vm_ip` → fail closed.

  On `:no_pool`/`:pool_exhausted` (B-079) fall back to the project's own static
  `vm_ip` (its own address is never a collision). But when there is ALSO no
  static vm_ip (reuse/dependent projects carry `vm_ip: nil`), we must NOT hand
  `ip: nil` to Fusebox — it self-derives an unreserved address that collides
  with other projects' pool blocks (the recurring DuplicateObservedIp page).
  Fail closed so the reconciler surfaces `:no_ip` on /drift as a config error to
  fix (give the placement a pool) rather than a thing to guess. Public so the
  policy is unit-testable without a live Fusebox node.
  """
  def resolve_vm_ip(project, server, artifact_hash, placement_name, opts \\ []) do
    case resolve_pool_ip_ensuring(project, server, artifact_hash, placement_name, opts) do
      {:ok, ip} ->
        {:ok, ip}

      # B-37: the pool could not be ensured (carve error, timeout, the task
      # crashed). Fail closed; never guess with the static vm_ip here.
      {:error, {:ensure_failed, _}} ->
        {:error, :no_ip}

      {:error, reason} ->
        static_fallback(project, server, reason)
    end
  end

  # B-37: a server added to `target_servers` after provisioning has no pool until
  # the hourly NetworkPoolBackstop runs, yet the reconciler starts its VM at once.
  # Ensure that one (project, server) pool here, where the address is needed, so
  # every path that places a VM (UI, MCP, composition) is covered.
  #
  # It runs OUTSIDE the dispatch transaction (Secrets.outside_transaction, as
  # B-16/B-34), on its own connection, so the new pool commits at once and the
  # carve lock (NetworkPoolPlanner) is held only for the carve. Self-deadlock
  # check: nothing earlier in a dispatch writes or row-locks
  # server_network_pools, placements or projects (the pre-steps are artifact,
  # node and plain reads), and the dispatch's own advisory lock has another key.
  #
  # `opts[:ensure_pool]`: true (default), false (skip: the static-fallback
  # tests), or a 0-arity function standing in for the ensure (tests).
  defp resolve_pool_ip_ensuring(project, server, artifact_hash, placement_name, opts) do
    case resolve_pool_ip(project.id, server.id, artifact_hash, placement_name) do
      {:error, :no_pool} = no_pool ->
        case ensure_fun(project, server, Keyword.get(opts, :ensure_pool, true)) do
          nil ->
            no_pool

          fun ->
            own_txn = OpsCenter.Repo.in_transaction?() and Secrets.boot_token_own_transaction?()

            case Secrets.outside_transaction(fun) do
              {:ok, result} ->
                Logger.info(
                  "Actuators.Fusebox ensured pool project=#{slug(project)} server=#{name(server)} result=#{inspect(result)} own_txn=#{own_txn} (B-37)"
                )

                resolve_pool_ip(project.id, server.id, artifact_hash, placement_name)

              other ->
                Logger.error(
                  "Actuators.Fusebox could not ensure a pool project=#{slug(project)} server=#{name(server)} result=#{inspect(other)} own_txn=#{own_txn} — failing closed (:no_ip) (B-37)"
                )

                {:error, {:ensure_failed, other}}
            end
        end

      other ->
        other
    end
  end

  defp ensure_fun(_project, _server, false), do: nil
  defp ensure_fun(_project, _server, fun) when is_function(fun, 0), do: fun

  defp ensure_fun(project, server, _true), do: fn -> NetworkPoolPlanner.ensure_pool_for(project.id, server.id) end

  # B-079/B-463 fallback to the project's own static vm_ip, now only when that
  # address is on THIS server's fc-bridge /24 (B-37): an address from another
  # server's subnet can never be reached through this host's gateway.
  defp static_fallback(project, server, reason) do
    ip = project.vm_ip

    cond do
      is_binary(ip) and ip != "" and in_server_subnet?(ip, server) ->
        Logger.info(
          "Actuators.Fusebox pool IP unavailable project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)} — using static vm_ip=#{ip}"
        )

        {:ok, ip}

      is_binary(ip) and ip != "" ->
        Logger.error(
          "Actuators.Fusebox no pool IP and static vm_ip=#{ip} is outside #{name(server)}'s fc-bridge subnet project=#{slug(project)} reason=#{inspect(reason)} — failing closed (:no_ip) (B-37)"
        )

        {:error, :no_ip}

      true ->
        Logger.error(
          "Actuators.Fusebox no pool IP and no static vm_ip project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)} — failing closed (:no_ip) to avoid an unreserved self-derive (B-463)"
        )

        {:error, :no_ip}
    end
  end

  defp in_server_subnet?(ip, server) do
    case Topology.fc_bridge_subnet(name(server)) do
      subnet when is_binary(subnet) -> same_slash24?(ip, subnet)
      _ -> false
    end
  end

  # The fc-bridge is a /24 per server: Topology.fc_bridge_subnet/1 returns only
  # the network address (172.20.N.0), and NetworkPoolPlanner carves every pool
  # inside `subnet .. subnet + 255` on the same assumption. If the bridge prefix
  # ever becomes configurable, derive it here instead (B-37). Anything that is
  # not a well-formed IPv4 address is never "in subnet".
  @fc_bridge_prefix_len 24

  defp same_slash24?(ip, subnet) do
    with {:ok, {a1, a2, a3, _}} <- :inet.parse_ipv4strict_address(String.to_charlist(ip)),
         {:ok, {b1, b2, b3, 0}} <- :inet.parse_ipv4strict_address(String.to_charlist(subnet)) do
      @fc_bridge_prefix_len == 24 and {a1, a2, a3} == {b1, b2, b3}
    else
      _ -> false
    end
  end

  defp deploy_opts(project, server, intent, placement_name, vm_name, vm_ip) do
    artifact_hash = intent.desired_version

    # B-395: size the VM from this replica's Placement (placement override →
    # Project fallback). Identical to today when no placement / a mirroring one.
    res = Placements.resources(project, server.name, placement_name)

    base = [
      replica_servers: replica_servers(intent),
      source_ref: source_ref(intent),
      release_name: project.release_name || project.slug,
      # B-4732: framework profile — Fusebox selects artifact-layout
      # verification and the guest start contract (BEAM daemon vs shim).
      stack: project.stack || :phoenix,
      # B-080 #2: name the target server so Fusebox can host-side register
      # the ops_center backend during the swap (the in-VM deriver can't
      # cover ops_center's own self-deploy window).
      server_name: server.name,
      memory: res.memory_mb || 512,
      cpu: res.cpu_units || 1,
      ip: vm_ip,
      health_port: project.port || 4000,
      health_path: project.health_path || "/health",
      # B-813: the SAME `vm_ip` resolved above is handed to EnvBuilder, so
      # RELEASE_NODE/CLUSTER_IP name the address this VM is actually given.
      # Previously both sides re-derived independently and could disagree.
      env_content:
        env_content(project, server.name, intent, placement_name,
          own_ip: vm_ip,
          prefer_observed: true
        ),
      # B-409: per-placement env file so a co-located sibling can't clobber it.
      env_file: env_file_path(project.slug, placement_name),
      # B-407/B-409: the placement label fusebox uses for the per-placement
      # vm_name + that its HeartbeatPump reports (→ ReplicaState placement key).
      # "default" for an un-composed project → byte-identical materialization.
      placement_name: placement_name,
      # B-445 §C9: does THIS VM need to run `bin/migrate`?
      #
      # Deciding is a control-plane call (manifest §2.8 — fusebox is a library
      # of host primitives, not a controller), so it is computed here and
      # fusebox merely obeys.
      run_migrations: migrate_on_start?(project, server, intent, placement_name)
    ]

    boot = issue_boot_token(project, server, intent, vm_name)

    base
    |> Keyword.merge(cluster_opts(project, server.name, artifact_hash, placement_name))
    |> maybe_put(:boot_token, boot && boot.token)
    # B-2849: the RESOLVED bundle rides the RPC so fusebox can write a one-shot
    # fallback file into the VM's rootfs — a VM started while ops_center is
    # unreachable boots from the frozen snapshot instead of crash-looping with
    # no secrets (the get-ops-center-back-up path).
    |> maybe_put(:bundle_map, boot && boot.bundle)
    |> maybe_put(:ops_center_url, ops_center_url_for(project))
    # B-120: Fusebox assembles a tarball artifact into a bootable image on the
    # target host and resizes it to the project's disk; without this the
    # assembled image keeps the (small) prebaked base size. No-op for legacy
    # ext4 artifacts (Fusebox ignores it on the direct-boot path).
    |> maybe_put(:disk_size_mb, res.disk_size_mb)
    |> maybe_put(:sidecar_drive, sidecar_drive_for(res))
    # B-200: tell Fusebox the source slug for a reuse-dependent (example_app_ingest
    # rides example_app's artifact) so it can auto-link the tarball under this slug
    # instead of an operator hand-creating the symlink on every source deploy.
    |> maybe_put(:artifact_source_slug, project.artifact_source_slug)
    # B-4732: flask entrypoint override (module:attr) for layout checks.
    |> maybe_put(:flask_entry, get_in(project.config || %{}, ["flask_app"]))
    # B-5179: how much of this VM's serial console Fusebox sends to the log store.
    |> Keyword.put(:console_logs, console_logs(project))
  end

  # Stacks whose app ships its own logs (the BEAM logger handler): their
  # logger lines on the console would only duplicate them (B-5179).
  @own_log_stacks [:phoenix, :otp]

  @doc """
  B-5179: how much of this project's VM console Fusebox sends to the log
  store: `:all`, `:system` (everything but the app's own logger lines:
  kernel, start scripts, crash output) or `:off`. `config["console_logs"]`
  ("all"/"system"/"off", or true/false) wins; otherwise `:system` for stacks
  that ship their own logs (phoenix, otp) and `:all` for every other stack,
  whose console is their only log path. Fusebox strips and redacts forwarded
  lines (best effort).
  """
  @spec console_logs(map()) :: :all | :system | :off
  def console_logs(project) do
    case get_in(project.config || %{}, ["console_logs"]) do
      v when v in [true, "all", "on", "true"] -> :all
      "system" -> :system
      v when v in [false, "off", "false"] -> :off
      _ -> if (project.stack || :phoenix) in @own_log_stacks, do: :system, else: :all
    end
  end

  # The start path: decide, and consume a one-shot request it honours.
  defp migrate_on_start?(project, server, intent, placement_name) do
    decision = run_migrations?(project, server, intent, placement_name)
    if decision, do: consume_migration_request(intent)
    decision
  end

  @doc """
  B-5264: clear a one-shot migration request once a VM start honoured it.
  Only clears the request this start saw (a newer one stays). Best-effort:
  a request left behind costs one redundant migrate, never a skipped one.
  """
  @spec consume_migration_request(map()) :: :consumed | :none
  def consume_migration_request(%{id: id, migrate_requested_at: %DateTime{} = at}) do
    OpsCenter.Domain.ProjectIntent
    |> Ash.Query.filter(id == ^id and migrate_requested_at == ^at)
    |> Ash.bulk_update(:clear_migration_request, %{},
      authorize?: false,
      strategy: [:atomic, :stream]
    )

    :consumed
  rescue
    e ->
      Logger.warning("Actuators.Fusebox: migration request of intent #{id} not cleared: #{Exception.message(e)}")

      :consumed
  end

  def consume_migration_request(_intent), do: :none

  @doc """
  B-445 §C9: should this VM start run `bin/migrate`?

  ## Why this exists

  `app_migrate` is the whole deploy bottleneck. Measured 2026-07-28 with the
  §C9 spans, a blog VM start decomposed as:

      app_migrate         89.0s   <-- this
      app_stop_sweep      13.5s
      app_migrate_settle   9.0s
      app_stability        8.0s
      app_beam_appear      2.0s
      everything else     ~0.1s
      ----------------------------
      start_app          122.0s

  and blog reported `migrations_pending = 0` on both replicas. So the 89s
  bought nothing: `bin/migrate` execs `Release.migrate` in a SEPARATE
  transient BEAM, which cold-boots the app's whole module tree off a
  freshly-cloned zvol just to discover there is nothing to apply, gets
  killed, and then the daemon BEAM boots again. Every VM start pays BEAM
  startup twice.

  Worse, it is paid PER VM. All six example_app placements share
  `database_name = example_app`, so one example_app deploy runs the same
  migration check six times against one database — ~9 minutes of pure
  duplication.

  ## The rule, and why it is safe

  Run migrations on the FIRST VM of a version; skip on the rest.

  "The rest" is defined by evidence, not by ordering: skip only when some
  OTHER replica of this project is already observed on this exact
  `desired_version` AND healthy. That is proof the migration for this version
  ran to completion and the app booted against the resulting schema — a VM
  cannot be healthy on version V if V's migrations failed.

  Everything else migrates. No peer, an unhealthy peer, a peer on a different
  version, a cold start, a read error — all fall through to `true`. The
  degenerate direction is a redundant no-op migrate (today's behaviour, 89s);
  the dangerous direction is booting against an unmigrated schema, and it is
  unreachable from here.
  """
  @spec run_migrations?(map(), map(), map(), String.t()) :: boolean()
  # B-5264: a one-shot request (an anonymised refresh replaced the database
  # under an unchanged version) wins over any peer evidence.
  def run_migrations?(_project, _server, %{migrate_requested_at: %DateTime{}}, _placement_name), do: true

  def run_migrations?(project, server, intent, placement_name) do
    # `authorize?: false` is REQUIRED. The actuator runs with NO ACTOR and
    # ReplicaState's read policy is actor-gated, so an authorized read returns
    # {:error, %Ash.Error.Forbidden{}} on EVERY call. Without it the clause
    # below fell through to `true` and the gate was INERT from the moment it
    # deployed — it skipped nothing across two real example_app deploys while
    # looking like it was correctly declining to skip. Same defect as B-767
    # ("Convergers reading HostFact were Forbidden on every tick").
    case ReplicaState
         |> Ash.Query.filter(project_id == ^project.id)
         |> Ash.Query.filter(observed_version == ^intent.desired_version)
         |> SafeRead.read(authorize?: false) do
      {:ok, replicas} when is_list(replicas) ->
        not peer_proves_migrated?(replicas, server.id, placement_name)

      other ->
        # Fail toward correctness — an unnecessary migrate costs ~89s, a wrong
        # skip boots against an unmigrated schema. But do NOT fail SILENTLY:
        # an unreadable peer set means the gate is not working at all, and that
        # must be distinguishable from "correctly decided not to skip". This
        # log is the difference between a degraded optimisation and an
        # invisible one.
        Logger.warning(
          "Actuators.Fusebox run_migrations?: peer read FAILED for #{slug(project)} " <>
            "placement=#{placement_name} — migrating unconditionally (gate inert). " <>
            "reason=#{inspect(other, limit: 3)}"
        )

        true
    end
  end

  @doc """
  B-445 §C9: the pure half — do these already-on-target replicas PROVE this
  version's migrations ran?

  Split from the DB read so the safety rule is testable without a database,
  and so the rule itself is readable in one place. `replicas` are rows already
  filtered to `observed_version == desired_version`.

  True only when some replica OTHER than this one (a different server or a
  different placement) is healthy on the target AND reports
  `migrations_pending == 0`.

  Health alone is deliberately NOT sufficient. An app can boot and serve with
  migrations outstanding — blog carried `schema_migrations_lagging` for weeks
  while answering 200 — so "healthy on version V" does not imply "V's
  migrations ran". `migrations_pending` (B-103, manifest §3.3) is the signal
  that measures the thing directly, and it is written by the in-VM sender
  which is the only party that can see the repo's migration state.

  `nil` (the app does not report it) is unknown, not zero, so it never
  authorises a skip — `Map.get(r, :migrations_pending) == 0` is deliberately
  an exact match rather than a truthy test.
  """
  @spec peer_proves_migrated?([map()], term(), String.t()) :: boolean()
  def peer_proves_migrated?(replicas, server_id, placement_name) when is_list(replicas) do
    Enum.any?(replicas, fn r ->
      different_replica?(r, server_id, placement_name) and r.health == :ok and
        Map.get(r, :migrations_pending) == 0
    end)
  end

  # Same server AND same placement is this VM's own predecessor row.
  defp different_replica?(r, server_id, placement_name) do
    not (r.server_id == server_id and r.placement_name == placement_name)
  end

  # OpsCenter is its own bundle issuer — passing `:ops_center_url`
  # for the ops_center project causes Fusebox to write
  # /run/ops/endpoint inside the new ops_center VM, which then drives
  # `OpsCenter.Runtime.Application.start → bootstrap! → fetch-from-self` at
  # boot, a guaranteed crash loop. Skip the opt for ops_center; tenant
  # projects get the standard `vm_callback_url` (HAProxy URL).
  defp ops_center_url_for(%{slug: "ops_center"}), do: nil
  defp ops_center_url_for(_), do: vm_callback_url()

  defp resolve_pool_ip(project_id, server_id, artifact_hash, placement_name) do
    OpsCenter.Domain.NetworkPool.resolve_ip(project_id, server_id, artifact_hash, placement_name)
  end

  defp vm_callback_url do
    Application.get_env(:ops_center, :vm_callback_url)
  end

  # B-057: a project that declares a `sidecar_path` (e.g. build_agent's
  # persistent build cache at /var/lib/build_agent/cache.ext4) gets that
  # volume mounted on every reconciler-driven swap. Generalized from the
  # prior hardcoded `slug == "build_agent"` check so no project slug is
  # special-cased in the actuator.
  defp sidecar_drive_for(%{sidecar_path: path}) when is_binary(path) and path != "", do: path
  defp sidecar_drive_for(_), do: nil

  # Mirrors `Fusebox.ControlPlane.vm_name/3` exactly (B-409). The formula is part
  # of Fusebox's public contract (`fusebox/lib/fusebox/control_plane.ex`) — both
  # sides MUST move together or boot-token / reap targeting de-correlate.
  # `<slug>-<name>-<hash12>` for a non-default placement; `<slug>-<hash12>` for
  # "default" (byte-identical to the pre-placement scheme).
  defp predicted_vm_name(slug, artifact_hash, placement_name) when is_binary(slug) and is_binary(artifact_hash) do
    base = String.replace(slug, "_", "-")
    short = String.slice(artifact_hash, 0, 12)

    if placement_name in [nil, "default"],
      do: "#{base}-#{short}",
      else: "#{base}-#{placement_name}-#{short}"
  end

  defp predicted_vm_name(_, _, _), do: nil

  # B-409: per-placement env file so two co-located placements never clobber each
  # other's env. `<slug>.env` for "default" (byte-identical).
  defp env_file_path(slug, name) when name in [nil, "default"], do: "/etc/firecracker/#{slug}.env"

  defp env_file_path(slug, placement_name), do: "/etc/firecracker/#{slug}-#{placement_name}.env"

  defp issue_boot_token(_project, _server, _intent, nil), do: nil

  defp issue_boot_token(project, server, intent, vm_name) do
    case Secrets.issue_boot_token(
           project,
           server.name,
           intent.desired_version,
           vm_name,
           config_hash: intent.desired_config_hash
         ) do
      # B-2849: the RESOLVED bundle rides the RPC too (fusebox writes a one-shot
      # fallback file into the VM's rootfs for the ops_center-down boot path).
      {:ok, %{token: token, bundle: bundle}} ->
        %{token: token, bundle: bundle}

      {:error, reason} ->
        # Token issuance failure does NOT block the deploy. Pre-Phase-C
        # projects don't read the token; once a project's bootstrap
        # depends on it, the VM will fail to start and the reconciler
        # will surface the error on the next tick.
        Logger.warning(
          "Actuators.Fusebox issue_boot_token failed slug=#{project.slug} server=#{server.name} reason=#{inspect(reason)}"
        )

        nil
    end
  end

  defp env_content(project, server_name, intent, placement_name, extra) do
    OpsCenter.ControlPlane.EnvBuilder.build(
      project,
      server_name,
      Keyword.merge(
        [
          artifact_hash: intent && intent.desired_version,
          config_hash: intent && intent.desired_config_hash,
          placement_name: placement_name
        ],
        extra
      )
    )
  rescue
    err ->
      Logger.warning(
        "Actuators.Fusebox env_content failed project=#{project.slug} server=#{server_name} reason=#{Exception.message(err)}"
      )

      nil
  end

  # B-178: the position-in-replica_servers `server_index/2` and the local
  # `cluster_ip/3` derivation were removed — the overlay address is owned by
  # `OpsCenter.Topology.project_cluster_ip/3` (single writer, manifest §4).
  # The old position-based index silently disagreed with EnvBuilder's
  # serverN-ordinal index for any server beyond the legacy pair.

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, _key, ""), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  @doc false
  # B-5167: the VM's cluster NIC. Only a project that uses the overlay
  # (Project.cluster_overlay?/1) gets a bridge, and the cluster IP only with
  # one: fusebox attaches the tap to the bridge, and a bridge the
  # installation never created stops the VM.
  # B-178: the overlay IP comes from OpsCenter.Topology, the SAME function
  # EnvBuilder uses for CLUSTER_IP/RELEASE_NODE, so the guest's eth1 address
  # and the BEAM's dist bind can never disagree.
  # B-409: keyed by placement too, so co-located VMs get distinct dist IPs.
  def cluster_opts(project, server_name, artifact_hash, placement_name) do
    case Project.cluster_bridge(project) do
      nil ->
        []

      bridge ->
        maybe_put(
          [cluster_bridge: bridge],
          :cluster_ip,
          Topology.project_cluster_ip(
            project.network_id,
            server_name,
            artifact_hash,
            placement_name
          )
        )
    end
  end

  @doc """
  B-120: a `:tarball` artifact lives at `<hash>.tar.gz`; tell Fusebox the
  extension so distribution copies the right file and start_vm assembles it
  (rather than relying on a disk probe). `:image` artifacts use the default
  `.ext4` path, so no opt is needed (keeps legacy behaviour byte-identical).
  Public for unit testing, mirroring `recreate_swap?/1`.
  """
  def artifact_kind_opts(%{artifact_kind: :tarball}), do: [extension: "tar.gz"]
  def artifact_kind_opts(_artifact), do: []

  @impl true
  def apply_config(%{project: project, server: server, intent: intent, decision: decision} = ctx) do
    Logger.info(
      "Actuators.Fusebox apply_config project=#{slug(project)} server=#{name(server)} hash=#{short(decision.desired_config_hash)}"
    )

    # B-091: apply_config regenerates the on-disk env file (`:env_file`
    # bindings only) and restarts the VM in place — but the sealed boot-token
    # bundle (`:bundle` bindings, e.g. build_agent's DEPLOY_KEY_*) is
    # otherwise re-sealed only on a full version swap. Re-seal it here, before
    # the restart, so a bundle-secret change converges to the running VM on
    # this same tick.
    #
    # B-34: the reseal commits on its own (Secrets.reseal_for_replica), and a
    # failed one stops here: restarting would boot the VM on stale secrets
    # while reporting success. The Loop retries; the failure shows as drift.
    with :ok <- reseal_boot_bundle(project, server, intent, decision),
         {:ok, node} <- resolve_node(server),
         :ok <- check_node_reachable(node) do
      ensure_restart_token(node, project, server, intent, ctx)

      args = [
        project.slug,
        decision.desired_config_hash,
        config_opts(project, server, intent, placement_name(ctx))
      ]

      log_rpc(:apply_config, node, project, server)

      node
      |> rpc_call(@rpc_module, :apply_config, args, @timeout_apply_config)
      |> log_outcome(:apply_config, project, server)
    else
      {:error, reason} = err ->
        Logger.warning(
          "Actuators.Fusebox apply_config pre-flight failed project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)}"
        )

        err
    end
  end

  # B-091: re-seal the running VM's boot-token bundle from current bindings
  # so apply_config's in-place restart delivers `:bundle` secret changes.
  # A missing version or server is a no-op (:ok). B-34: a failed reseal is an
  # error that stops apply_config before the restart.
  defp reseal_boot_bundle(project, server, intent, decision) do
    version = intent && intent.desired_version
    server_name = server && server.name

    if is_binary(version) and is_binary(server_name) do
      Secrets.reseal_for_replica(project.slug, version, server_name, decision.desired_config_hash)
    else
      :ok
    end
  rescue
    e ->
      Logger.error("Actuators.Fusebox reseal_boot_bundle failed project=#{slug(project)} reason=#{Exception.message(e)}")

      {:error, {:reseal_failed, Exception.message(e)}}
  end

  # B-339: apply_config restarts the app in place, and the in-VM bootstrap then
  # re-presents /run/ops/boot-token. That only works while this VM's CONSUMED
  # token row exists — the reseal above updates it, but reseal cannot create one.
  # A VM with no such row (every VM whose row the pre-B-1549 pruner deleted, or
  # any future loss) restarts into a permanent 401 and stays app-dead. So when
  # this exact VM holds no delivery row, mint a fresh token and stage it on the VM
  # BEFORE the restart: the restart consumes it within seconds and it becomes the
  # VM's delivery row. If the restart is slower than the TTL, BootTokenRefresher
  # rotates the now-unconsumed row for the app-dead VM.
  #
  # Only when missing: a VM with a working row keeps its credential untouched, and
  # no extra bearer is minted for it. Best-effort — any failure is logged and the
  # restart proceeds exactly as before.
  defp ensure_restart_token(node, project, server, intent, ctx) do
    version = intent && intent.desired_version
    placement = placement_name(ctx)
    vm_name = replica_vm_name(ctx) || predicted_vm_name(project.slug, version, placement)

    cond do
      not (is_binary(version) and is_binary(vm_name) and is_binary(server.name)) ->
        :ok

      Secrets.delivery_token_present?(project.slug, version, server.name, vm_name) ->
        :ok

      boot = issue_boot_token(project, server, intent, vm_name) ->
        # B-2849 made issue_boot_token/4 return %{token, bundle}; this B-339
        # path stages only the token string (fusebox guards `is_binary(token)`).
        # Passing the whole map crashed fusebox with function_clause, and the
        # crash reason carried the plaintext bundle into the warning below.
        push_args = [project.slug, version, boot.token, [placement_name: placement]]

        case rpc_call(node, @rpc_module, :push_boot_token, push_args, @timeout_push_boot_token) do
          :ok ->
            Logger.info(
              "Actuators.Fusebox apply_config staged a fresh boot token (no delivery row) project=#{slug(project)} server=#{name(server)} vm=#{vm_name}"
            )

          {:error, reason} ->
            Logger.warning(
              "Actuators.Fusebox apply_config boot-token push failed project=#{slug(project)} server=#{name(server)} vm=#{vm_name} reason=#{inspect(reason)}"
            )
        end

        :ok

      true ->
        :ok
    end
  rescue
    e ->
      Logger.warning(
        "Actuators.Fusebox ensure_restart_token failed project=#{slug(project)} reason=#{Exception.message(e)}"
      )

      :ok
  end

  defp replica_vm_name(%{replica: %{vm_name: vm_name}}) when is_binary(vm_name) and vm_name != "", do: vm_name

  defp replica_vm_name(_ctx), do: nil

  ## Phased swap callbacks (manifest §3.4.1).

  @impl true
  def swap_start_new(%{project: project, server: server, intent: intent, artifact: artifact, decision: decision} = ctx) do
    target = decision.desired_version

    Logger.info(
      "Actuators.Fusebox swap_start_new project=#{slug(project)} server=#{name(server)} target=#{short(target)}"
    )

    with :ok <- check_artifact_ready(artifact),
         :ok <-
           ensure_artifact_present(
             with_reuse_presence(artifact, project),
             server,
             artifact_kind_opts(artifact)
           ),
         {:ok, node} <- resolve_node(server),
         :ok <- check_node_reachable(node),
         {:ok, swap_opts} <- swap_deploy_opts(project, server, intent, placement_name(ctx)) do
      args = [
        project.slug,
        target,
        decision.desired_config_hash,
        swap_opts ++ artifact_kind_opts(artifact)
      ]

      log_rpc(:start_vm_for_version, node, project, server)

      node
      |> rpc_call(@rpc_module, :start_vm_for_version, args, @timeout_swap_start)
      |> heal_if_artifact_missing(artifact, server)
      |> log_outcome(:swap_start_new, project, server)
    else
      {:error, reason} = err ->
        Logger.warning(
          "Actuators.Fusebox swap_start_new pre-flight failed project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)}"
        )

        err
    end
  end

  @impl true
  def swap_health_check_new(%{project: project, server: server, decision: decision} = ctx) do
    # Use the swap_target_version from the replica/decision, not the
    # current intent.desired_version — desired may have moved since
    # the swap started but the in-flight swap should converge to its
    # snapshotted target.
    target = decision.swap_target_version || decision.desired_version

    Logger.info(
      "Actuators.Fusebox swap_health_check_new project=#{slug(project)} server=#{name(server)} " <>
        "target=#{short(target)} strategy=#{project.health_check_strategy}"
    )

    case project.health_check_strategy do
      # B-126: pull-mode VMs (build_agent) serve no HTTP /health on their
      # `port`, so the probe below can never pass — the swap rolls back
      # forever and the VM has to run paused. Gate on the in-VM heartbeat
      # instead. A genuinely-dead VM never self-reports observed==target +
      # health==:ok with a fresh heartbeat, so the gate still fails and the
      # swap rolls back after grace — same safety as the HTTP path.
      :heartbeat ->
        heartbeat_health_gate(project, server, target, Map.get(ctx, :replica))

      _http ->
        http_health_gate(project, server, target)
    end
  end

  defp http_health_gate(project, server, target) do
    with {:ok, node} <- resolve_node(server),
         :ok <- check_node_reachable(node) do
      args = [project.slug, target, [health_port: project.port || 4000]]

      log_rpc(:health_check_vm, node, project, server)

      node
      |> rpc_call(@rpc_module, :health_check_vm, args, @timeout_swap_health)
      |> log_outcome(:swap_health_check_new, project, server)
    else
      {:error, reason} = err ->
        Logger.warning(
          "Actuators.Fusebox swap_health_check_new pre-flight failed project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)}"
        )

        err
    end
  end

  # Heartbeat-strategy gate (B-126). The new VM is healthy once its own
  # heartbeat confirms it: observed_version == target (HeartbeatPump only
  # writes observed from a running VM, so this implies the new VM booted
  # and reported), health == :ok (the app self-reports; HeartbeatWatchdog
  # degrades this to :down when heartbeats stop), and the heartbeat is
  # fresh. Otherwise {:error, :awaiting_heartbeat}: the phase stays put
  # and retries next tick; past the health-check grace the reconciler
  # rolls the swap back exactly as a failing HTTP probe would.
  @heartbeat_fresh_seconds 120

  defp heartbeat_health_gate(project, server, target, replica) do
    observed = replica && replica.observed_version
    health = replica && replica.health

    if observed == target and health == :ok and heartbeat_fresh?(replica) do
      Logger.info(
        "Actuators.Fusebox swap_health_check_new heartbeat ok project=#{slug(project)} " <>
          "server=#{name(server)} observed=#{short(observed)}"
      )

      :ok
    else
      Logger.info(
        "Actuators.Fusebox swap_health_check_new heartbeat awaiting project=#{slug(project)} " <>
          "server=#{name(server)} target=#{short(target)} observed=#{short(observed)} health=#{inspect(health)}"
      )

      {:error, :awaiting_heartbeat}
    end
  end

  defp heartbeat_fresh?(%{last_heartbeat_at: %DateTime{} = at}),
    do: DateTime.diff(DateTime.utc_now(), at) <= @heartbeat_fresh_seconds

  defp heartbeat_fresh?(_), do: false

  @impl true
  def swap_haproxy_converge(%{server: server} = ctx) do
    if haproxy_less_host?(server),
      do: swap_verify_on_edges(ctx),
      else: swap_haproxy_converge_local(ctx)
  end

  # 2026-10-04: a host that DECLARES its capabilities without `haproxy_serve`
  # (several hosts, class build_hosts) runs no HAProxy. coding_agent on a build host was
  # the first HTTP replica on such a host: the converge RPC failed `:enoent`
  # and the B-977 verify read a socket that does not exist, so every swap there
  # sat in swap_wait_haproxy until the next deploy superseded it (paged as
  # ConvergenceStuck after 2 h). A host with no capability list at all keeps
  # the local path — absence of data is not a declaration.
  @doc false
  def haproxy_less_host?(%{metadata: %{"capabilities" => caps}}) when is_list(caps), do: "haproxy_serve" not in caps

  def haproxy_less_host?(_), do: false

  # Such a replica is served by the edges' `be_<slug>` (the HAProxyDeriver
  # authors its `sN` line there over the mesh), so the B-977 question — "does
  # the edge serve the NEW VM's address?" — is asked of every edge instead.
  defp swap_verify_on_edges(%{project: project, server: server, decision: decision} = ctx) do
    target = decision.swap_target_version || decision.desired_version

    with {:ok, node} <- resolve_node(server),
         :ok <- check_node_reachable(node),
         {:ok, edges} <- haproxy_edge_nodes() do
      verify_swing_on_edges(node, edges, project, server, target, placement_name(ctx))
    end
  end

  defp haproxy_edge_nodes do
    case OpsCenter.Domain.Server.names_with_capability("haproxy_serve") do
      {:ok, names} ->
        nodes =
          for name <- Enum.sort(names), {:ok, n} <- [resolve_node(%{name: name})], do: {name, n}

        if nodes == [], do: {:error, :no_haproxy_edges}, else: {:ok, nodes}

      {:error, reason} ->
        {:error, {:haproxy_edges_unreadable, reason}}
    end
  end

  @doc """
  The B-977 verify for a replica on a host without HAProxy: the new VM's
  address (asked of the swap host's fusebox, `node`) must be UP in
  `be_<slug>` on EVERY edge in `edges` (`[{server_name, node}]`).
  """
  @spec verify_swing_on_edges(
          node(),
          [{String.t(), node()}],
          struct(),
          struct(),
          String.t() | nil,
          String.t()
        ) ::
          :ok | {:error, term()}
  def verify_swing_on_edges(node, edges, project, server, target, placement_name) do
    with {:ok, expected_ip} <- target_vm_ip(node, project, target, placement_name) do
      deadline = System.monotonic_time(:millisecond) + haproxy_verify_budget_ms()

      failed =
        for {edge, edge_node} <- edges,
            (verdict = poll_backend_until_serving(edge_node, project, expected_ip, deadline)) !=
              :ok,
            do: {edge, verdict}

      cond do
        failed == [] ->
          Logger.info(
            "Actuators.Fusebox swap_haproxy_converge ok project=#{slug(project)} server=#{name(server)} " <>
              "— no local HAProxy; verified UP at #{expected_ip} on edges #{Enum.map_join(edges, ",", &elem(&1, 0))}"
          )

          :ok

        swap_haproxy_verify_mode() == :observe ->
          Logger.error(
            "Actuators.Fusebox swap_haproxy_converge UNVERIFIED on edges project=#{slug(project)} " <>
              "server=#{name(server)} failed=#{inspect(failed)} — :observe, ADVANCING ANYWAY"
          )

          :ok

        true ->
          Logger.error(
            "Actuators.Fusebox swap_haproxy_converge UNVERIFIED on edges project=#{slug(project)} " <>
              "server=#{name(server)} target=#{short(target)} failed=#{inspect(failed)}"
          )

          {:error, {:edges_not_serving_new_address, failed}}
      end
    end
  end

  defp swap_haproxy_converge_local(%{project: project, server: server, decision: decision} = ctx) do
    target = decision.swap_target_version || decision.desired_version
    placement = placement_name(ctx)

    Logger.info(
      "Actuators.Fusebox swap_haproxy_converge project=#{slug(project)} server=#{name(server)} target=#{short(target)}"
    )

    with {:ok, node} <- resolve_node(server),
         :ok <- check_node_reachable(node) do
      # B-051: pass domains + health config so Fusebox can register the
      # new VM in HAProxy before the reload. This is the LATE registration
      # point — the VM is already proven healthy by swap_health_check_new.
      domains = project_domains(project)

      args = [
        project.slug,
        target,
        [
          domains: domains,
          health_port: project.port || 4000,
          health_path: project.health_path || "/health"
        ]
      ]

      log_rpc(:haproxy_converge, node, project, server)

      case :rpc.call(node, @rpc_module, :haproxy_converge, args, @timeout_haproxy_converge) do
        :ok ->
          # B-977: a `:ok` from the converge RPC means "fusebox believes it
          # applied the change", NOT "the edge now serves the new VM". On
          # 2026-08-07 this exact call returned `:ok` for ops_center/a compute host at
          # 10:02:50 (fusebox logged `HAProxy service registered via Runtime
          # API`), the gate certified the swing, `swap_reap_old` stopped the old
          # VM 40s later — and a compute host's `be_ops_center` was pointing at a dead
          # address for 17 minutes. The gate must be judged by HAProxy truth
          # ([[B-359]]'s contract), not by the callee's own report of itself.
          verify_haproxy_swing(node, project, server, target, placement)

        # B-050: the B-028 transition window is closed. If Fusebox doesn't
        # implement haproxy_converge/3, fail the gate so the swap stays in
        # :swap_wait_haproxy (visible on /drift) rather than advancing past
        # a no-op gate. Operator must update Fusebox or manually intervene.
        {:badrpc, {:EXIT, {:undef, _}}} ->
          Logger.error(
            "Actuators.Fusebox swap_haproxy_converge: Fusebox.ControlPlane.haproxy_converge/3 not implemented on #{node} — failing gate (B-050)"
          )

          {:error, :haproxy_converge_not_implemented}

        {:error, reason} ->
          Logger.warning(
            "Actuators.Fusebox swap_haproxy_converge error project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)}"
          )

          {:error, reason}

        {:badrpc, :timeout} ->
          {:error, :timeout}

        {:badrpc, reason} ->
          {:error, {:rpc, reason}}

        other ->
          {:error, {:unexpected, other}}
      end
    else
      {:error, reason} = err ->
        Logger.warning(
          "Actuators.Fusebox swap_haproxy_converge pre-flight failed project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)}"
        )

        err
    end
  end

  ## B-977 — HAProxy-truth verification of the swing

  @doc """
  B-977: confirm THIS host's HAProxy is actually serving the new VM before
  `swap_wait_haproxy` reports `:ok`.

  `swap_reap_old` is explicitly built to trust this gate — it stops the OLD VM
  the moment the gate goes green. So the gate passing without the edge having
  moved is not a bookkeeping wart, it is an outage generator: the reap converts
  "HAProxy still points at the old address" into "HAProxy points at a dead
  address" (2026-08-07, 17 minutes of 50% 503s on `ops-center.example.org`, plus the
  whole-host `recreate_app_dead` cascade that followed — see [[B-978]]).

  Two facts, both read from the target host, neither taken on trust:

    1. the target VM's IP as **fusebox reports it** (`Fusebox.VM.ip/1` on the
       name fusebox itself derives, so this is the same address the converge
       tried to install), and
    2. the live `be_<slug>` server table from that host's HAProxy **runtime
       socket** (`show servers state`) — not the on-disk snippet. The file is
       not the live source of truth on this fleet: on 2026-08-07 a compute host's
       `haproxy.cfg` dated from the previous day while its runtime carried the
       current addresses, and fusebox's own `register_service/1` returns `:ok`
       without touching HAProxy at all when the on-disk snippet is
       byte-identical.

  Returns `:ok` only when some server in `be_<slug>` is UP **at that address**.
  Otherwise `{:error, …}` — the phase stays `:swap_wait_haproxy`, the old VM
  stays in rotation, `HAProxyStale` pages at 60s, and the next tick retries the
  (idempotent) converge.

  ## Off-switch

      config :ops_center, :swap_haproxy_verify_mode, :observe

  `:enforce` (default) fails the gate; `:observe` logs the same verdict at
  `:error` and lets the swap advance — the pre-B-977 behaviour, kept as a
  runtime escape hatch so a misfiring verifier can be silenced without a deploy
  (the B-654 / B-396 off-switch discipline).
  """
  @spec verify_haproxy_swing(node(), struct(), struct(), String.t() | nil, String.t()) ::
          :ok | {:error, term()}
  def verify_haproxy_swing(node, project, server, target, placement_name) do
    case haproxy_swing_verdict(node, project, target, placement_name) do
      :ok ->
        Logger.info(
          "Actuators.Fusebox swap_haproxy_converge ok project=#{slug(project)} server=#{name(server)} " <>
            "— verified UP in be_#{slug(project)} at the new address (B-977)"
        )

        :ok

      {:error, reason} = err ->
        if swap_haproxy_verify_mode() == :enforce do
          Logger.error(
            "Actuators.Fusebox swap_haproxy_converge UNVERIFIED project=#{slug(project)} " <>
              "server=#{name(server)} target=#{short(target)} reason=#{inspect(reason)} — failing the " <>
              "gate so the old VM stays in rotation (B-977)"
          )

          err
        else
          Logger.error(
            "Actuators.Fusebox swap_haproxy_converge UNVERIFIED project=#{slug(project)} " <>
              "server=#{name(server)} target=#{short(target)} reason=#{inspect(reason)} — " <>
              "swap_haproxy_verify_mode=:observe, ADVANCING ANYWAY (B-977 off-switch)"
          )

          :ok
        end
    end
  end

  @doc "B-977: `:enforce` (default) | `:observe`. See `verify_haproxy_swing/5`."
  @spec swap_haproxy_verify_mode() :: :enforce | :observe
  def swap_haproxy_verify_mode do
    case Application.get_env(:ops_center, :swap_haproxy_verify_mode, :enforce) do
      :observe -> :observe
      _ -> :enforce
    end
  end

  # Resolve the expected address once, then poll HAProxy truth until it agrees
  # or the budget runs out. An unreadable backend is NOT a pass: "I could not
  # look" and "I looked and it is serving" must not collapse to the same answer
  # (manifest §1.6 — visibility before action). It is an ordinary gate failure,
  # so it retries next tick and pages via HAProxyStale rather than releasing the
  # reaper.
  defp haproxy_swing_verdict(node, project, target, placement_name) do
    with {:ok, expected_ip} <- target_vm_ip(node, project, target, placement_name) do
      poll_backend_until_serving(
        node,
        project,
        expected_ip,
        System.monotonic_time(:millisecond) + haproxy_verify_budget_ms()
      )
    end
  end

  defp poll_backend_until_serving(node, project, expected_ip, deadline) do
    verdict =
      case backend_servers(node, project) do
        {:ok, servers} -> serving_verdict(expected_ip, servers)
        {:error, reason} -> {:error, {:haproxy_unreadable, reason}}
      end

    cond do
      verdict == :ok ->
        :ok

      System.monotonic_time(:millisecond) + @haproxy_verify_poll_ms >= deadline ->
        verdict

      true ->
        Process.sleep(@haproxy_verify_poll_ms)
        poll_backend_until_serving(node, project, expected_ip, deadline)
    end
  end

  @doc """
  B-977 (pure): is `expected_ip` present and UP in this `be_<slug>` server table?

  `servers` is the parsed `show servers state` output —
  `[%{name: label, addr: ip, port: port, state: :up | :down | :maint | :drain}]`.

  Deliberately matched on ADDRESS, not on the `sN` label: the 2026-08-07 failure
  had the host's own slot present and UP the whole time — it was UP at the
  *outgoing* VM's address, which is precisely why a label/state-only check (what
  [[B-359]]'s `haproxy_up_servers/1` gives) would have certified the swing too.
  """
  @spec serving_verdict(String.t(), [map()]) :: :ok | {:error, term()}
  def serving_verdict(expected_ip, servers) when is_binary(expected_ip) and is_list(servers) do
    if Enum.any?(servers, &(Map.get(&1, :addr) == expected_ip and Map.get(&1, :state) == :up)) do
      :ok
    else
      {:error,
       {:haproxy_not_serving_new_address,
        %{
          expected: expected_ip,
          observed: Enum.map(servers, &{Map.get(&1, :name), Map.get(&1, :addr), Map.get(&1, :state)})
        }}}
    end
  end

  def serving_verdict(expected_ip, _servers), do: {:error, {:haproxy_not_serving_new_address, %{expected: expected_ip}}}

  # The address the converge tried to install, from fusebox's own view of the
  # running VM — the same `VM.ip(vm_name(slug, hash, placement))` the callee
  # used, so a mismatch here means the converge landed on a different address,
  # not that the two sides disagree about naming.
  defp target_vm_ip(node, project, target, placement_name) do
    case predicted_vm_name(slug(project), target, placement_name) do
      nil ->
        {:error, {:vm_ip_unknown, :no_target_version}}

      vm_name ->
        case Application.get_env(:ops_center, :swap_vm_ip_override) do
          %{} = overrides ->
            case Map.get(overrides, vm_name) do
              ip when is_binary(ip) -> {:ok, ip}
              other -> {:error, {:vm_ip_unknown, other}}
            end

          _ ->
            case :rpc.call(node, @vm_module, :ip, [vm_name], @timeout_haproxy_read) do
              {:ok, ip} when is_binary(ip) and ip != "" -> {:ok, ip}
              {:error, reason} -> {:error, {:vm_ip_unknown, reason}}
              {:badrpc, reason} -> {:error, {:vm_ip_unknown, {:rpc, reason}}}
              other -> {:error, {:vm_ip_unknown, {:unexpected, other}}}
            end
        end
    end
  end

  # Live server table for `be_<slug>` from the target host's HAProxy runtime
  # socket. `:haproxy_backend_servers_override` (`%{slug => [server] | {:error,
  # reason}}`) short-circuits the RPC — a test seam + ops escape hatch, nil in
  # prod, mirroring `:reconciler_haproxy_up_override`.
  defp backend_servers(node, project) do
    backend = "be_" <> slug(project)

    case Application.get_env(:ops_center, :haproxy_backend_servers_override) do
      %{} = overrides ->
        case Map.get(overrides, slug(project), {:error, :no_override}) do
          servers when is_list(servers) -> {:ok, servers}
          {:error, _} = err -> err
          other -> {:error, {:unexpected, other}}
        end

      _ ->
        case :rpc.call(
               node,
               @haproxy_runtime_module,
               :list_servers,
               [backend],
               @timeout_haproxy_read
             ) do
          {:ok, servers} when is_list(servers) -> {:ok, servers}
          {:error, reason} -> {:error, reason}
          {:badrpc, reason} -> {:error, {:rpc, reason}}
          other -> {:error, {:unexpected, other}}
        end
    end
  end

  defp haproxy_verify_budget_ms,
    do: Application.get_env(:ops_center, :swap_haproxy_verify_budget_ms, @haproxy_verify_budget_ms)

  @impl true
  def swap_reap(%{project: project, server: server} = ctx, target_hash) when is_binary(target_hash) do
    placement = placement_name(ctx)

    Logger.info(
      "Actuators.Fusebox swap_reap project=#{slug(project)} server=#{name(server)} " <>
        "placement=#{placement} target=#{short(target_hash)}"
    )

    with {:ok, node} <- resolve_node(server),
         :ok <- check_node_reachable(node) do
      log_rpc(:stop_vm_for_version, node, project, server)

      node
      |> rpc_call(
        @rpc_module,
        :stop_vm_for_version,
        # B-512: scope the stop to THIS placement's VM. Empty opts →
        # placement_of(nil) → the default/web VM name, so an app-dead ingest
        # reaped the co-located web VM (the B-474 mis-target). fusebox
        # vm_name(_, _, "default") == vm_name(_, _, nil), so this is a no-op for
        # the default placement and correct for the composed indexers.
        [project.slug, target_hash, [placement_name: placement]],
        @timeout_swap_reap
      )
      |> log_outcome(:swap_reap, project, server)
    else
      {:error, reason} = err ->
        Logger.warning(
          "Actuators.Fusebox swap_reap pre-flight failed project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)}"
        )

        err
    end
  end

  # Mirror of `deploy_opts/3` for the no-image config-only path:
  # supplies `env_content` so Fusebox.Env.write/2 lands the freshly-built
  # env on disk, and `env_file` + `release_name` so the in-VM restart
  # command picks up the right paths. Without `env_content`, Fusebox's
  # write_env is a no-op (legacy fallback) and the VM is restarted
  # against whatever was last on disk — which is exactly the manifest
  # §5.1 #1 gap.
  defp config_opts(project, server, intent, placement_name) do
    [
      replica_servers: replica_servers(intent),
      source_ref: source_ref(intent),
      release_name: project.release_name || project.slug,
      # B-4732: guest start-contract selection for the restart.
      stack: project.stack || :phoenix,
      # B-813: no vm_ip in scope here, but an apply_config target is already
      # running the desired version, so its own observed_ip is the right answer.
      env_content: env_content(project, server.name, intent, placement_name, prefer_observed: true),
      # B-409: per-placement env file (byte-identical for "default").
      env_file: env_file_path(project.slug, placement_name),
      # B-699: NAME the VM this config is for. Fusebox's apply_config used to
      # locate the target by slug alone, which on a host running two placements
      # of one project (a build host: build + parse) picked whichever it found first —
      # writing one placement's env into the other's VM and restarting it. The
      # victim's BEAM then bound a RELEASE_NODE / inet_dist_use_interface for an
      # address it does not hold and died on `eaddrnotavail`. `intent` is already
      # the PLACEMENT-effective intent (Loop overlays Placements.effective_intent),
      # so desired_version here is this placement's own pin.
      artifact_hash: intent && intent.desired_version,
      placement_name: placement_name,
      # B-899: TELL Fusebox which gate this placement can actually pass. Fusebox
      # is a primitive library, not a controller (manifest §2.8) — the strategy
      # is ours to decide, same as `:run_migrations`.
      #
      # `apply_config` ended in an unconditional HTTP GET on :4000/health. An
      # http-less placement (`:heartbeat` — example_app ingest/build/parse/compute,
      # build_agent) serves nothing there, so the gate could never pass: the
      # apply failed every time, Fusebox rolled the env back, the config hash
      # never advanced, and the reconciler re-dispatched forever. Four of
      # example_app's six placements were in that livelock on 2026-08-04, each
      # cycle restarting a live VM and holding the single-threaded Loop ~99s.
      #
      # This is B-278 #2 / B-141 — which taught the phased swap that http-less
      # placements need a different gate — applied to the path it never reached.
      # `project` here is already PLACEMENT-effective (the Loop overlays
      # `Placements.effective_project/3`), so `health_check_strategy` is this
      # placement's own, not the parent project's.
      health_gate: health_gate(project),
      # The probe port was hard-coded to 4000 downstream. `swap_health_check_new`
      # has always passed `project.port`; this path never did.
      health_port: project.port || 4000
    ] ++ config_migrate_opts()
  end

  # B-51: env keys whose change can point the app at another database.
  @db_env_prefixes ~w(DATABASE_ DB_ MYSQL_ MARIADB_ POSTGRES_ PG)

  @doc """
  B-51: a config-only apply keeps the version the replica already runs, whose
  schema is migrated already, so it restarts without `bin/migrate` unless the
  database settings changed. The host compares the env before and after on
  these prefixes and migrates when any differ, or when it has no previous env.
  A host without B-51 ignores the option and migrates, as before. Deliberately
  no `run_migrations: false` here: a host that forwards `:run_migrations`
  without B-51's comparison would then skip migrate even for a new database.
  """
  @spec config_migrate_opts() :: keyword()
  def config_migrate_opts, do: [migrate_if_env_changed: @db_env_prefixes]

  @doc """
  B-899: which health gate `apply_config` may use for this PLACEMENT-effective
  project. `:none` for `:heartbeat` placements (they serve no HTTP and
  self-report over the heartbeat), `:http` for everyone else.

  Public for unit testing, mirroring `artifact_kind_opts/1` — this predicate
  decides whether a placement can converge at all, and a gate that silently
  picks the wrong answer is exactly what B-899 was.
  """
  def health_gate(%{health_check_strategy: s}) when s in [:heartbeat, "heartbeat"], do: :none
  def health_gate(_project), do: :http

  ## Server name → Fusebox node

  @doc """
  Resolve a `Server` row to a Fusebox node atom.

  Delegates to `OpsCenter.Infrastructure.FirecrackerManager.fusebox_node/1`,
  which reads `:fusebox_mgmt_ips` from app config (e.g. `an old host` →
  `10.10.100.1`, `an old host` → `10.10.100.2`) and returns
  `:"fusebox@<mgmt_ip>"`.

  Returns `{:error, :unknown_server}` if the server's mgmt IP is not
  configured (e.g. in test environments without `:fusebox_mgmt_ips`).
  """
  @spec resolve_node(struct()) :: {:ok, node()} | {:error, term()}
  def resolve_node(%{name: server_name}) when is_binary(server_name) do
    case FirecrackerManager.fusebox_mgmt_ip(server_name) do
      nil ->
        {:error, :unknown_server}

      _ip ->
        {:ok, FirecrackerManager.fusebox_node(server_name)}
    end
  end

  def resolve_node(_), do: {:error, :unknown_server}

  # B-183: the PG data dataset (root-on-ZFS, B-163) and how many pre-migrate
  # snapshots to retain. Snapshots are nearly free on CoW; retention is the cost.
  @pg_dataset "rpool/postgres"
  @pg_premigrate_keep 10

  # Snapshot the PG dataset on the Patroni LEADER before a deploy's in-VM migrate.
  # Best-effort and NON-BLOCKING by contract: a project with no DB, an unreachable
  # leader, or a non-ZFS host all skip cleanly — a snapshot failure must never
  # fail a deploy (manifest: observability/recovery degradation < deploy failure).
  defp snapshot_pg_before_migrate(project, version) do
    db = Map.get(project, :database_name)

    if is_binary(db) and db != "" do
      case pg_leader_node() do
        {:ok, node} ->
          tag = "premigrate-#{project.slug}-#{short(version)}-#{System.os_time(:second)}"
          FirecrackerManager.ensure_fusebox_cookie(node)

          case :rpc.call(
                 node,
                 Fusebox.Zfs,
                 :snapshot_with_retention,
                 [@pg_dataset, tag, "premigrate", @pg_premigrate_keep],
                 30_000
               ) do
            {:ok, snap} ->
              Logger.info("Actuators.Fusebox pre-migrate snapshot #{snap} project=#{slug(project)}")

            {:error, :not_zfs} ->
              Logger.warning("Actuators.Fusebox: leader PG not on ZFS — no pre-migrate snapshot project=#{slug(project)}")

            other ->
              Logger.warning("Actuators.Fusebox pre-migrate snapshot failed project=#{slug(project)}: #{inspect(other)}")
          end

        {:error, reason} ->
          Logger.warning(
            "Actuators.Fusebox: no PG leader for pre-migrate snapshot project=#{slug(project)}: #{inspect(reason)}"
          )
      end
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "Actuators.Fusebox snapshot_pg_before_migrate crashed project=#{slug(project)}: #{Exception.message(e)}"
      )

      :ok
  end

  # The leader's Fusebox node, via the Patroni cluster view (B-350 source).
  defp pg_leader_node do
    case OpsCenter.Infrastructure.Patroni.cluster() do
      {:ok, %{members: members}} ->
        case Enum.find(members, &(&1["leader"] == true)) do
          %{"member" => name} when is_binary(name) ->
            if FirecrackerManager.fusebox_mgmt_ip(name),
              do: {:ok, FirecrackerManager.fusebox_node(name)},
              else: {:error, {:no_mgmt_ip, name}}

          _ ->
            {:error, :no_leader}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  B-122 #4 host-truth gate: does fusebox confirm a Firecracker VM for this
  project is actually running on `server`, independent of the guest app's
  heartbeat? Fail-SAFE: any uncertainty (unknown server, badrpc, unexpected
  reply) returns `false`, so the caller defaults to its existing self-heal
  (swap) and never suppresses recovery of a genuinely-gone VM.
  """
  @spec host_vm_running?(map()) :: boolean()
  def host_vm_running?(%{project: %{slug: slug}, server: server}) when is_binary(slug) do
    case resolve_node(server) do
      {:ok, node} ->
        case :rpc.call(node, @rpc_module, :vm_running?, [slug, []], @timeout_vm_running) do
          running? when is_boolean(running?) -> running?
          _ -> false
        end

      {:error, _} ->
        false
    end
  end

  def host_vm_running?(_), do: false

  @doc """
  B-359 cross-host swap gate: the labels of the servers currently UP in
  `server`'s HAProxy view of `be_<slug>` (HAProxy truth — does the edge actually
  have a serving backend, independent of the guest heartbeat). Returns
  `{:ok, [label]}` or `{:error, reason}`; the caller fails OPEN on error (does
  not gate), so an RPC failure can never deadlock a deploy.
  """
  @spec haproxy_up_servers(String.t(), struct()) :: {:ok, [String.t()]} | {:error, term()}
  def haproxy_up_servers(slug, server) when is_binary(slug) do
    with {:ok, node} <- resolve_node(server),
         :ok <- check_node_reachable(node) do
      case :rpc.call(node, @rpc_module, :haproxy_up_servers, [slug], @timeout_vm_running) do
        {:ok, labels} when is_list(labels) -> {:ok, labels}
        {:error, reason} -> {:error, reason}
        {:badrpc, reason} -> {:error, {:rpc, reason}}
        other -> {:error, {:unexpected, other}}
      end
    end
  end

  ## Pre-flight checks

  # B-200: a reuse-dependent's mirrored BuildArtifact row often has a stale/empty
  # `present_on_servers` — `MirrorArtifactToDependents` copies it at create time,
  # but the SOURCE artifact's `present_on` only grows later (after distribution),
  # so the mirror never catches up and the pre-flight wrongly fails
  # `:artifact_not_present`. The tarball physically lives under the source slug and
  # Fusebox auto-links it on start (B-200 leaf), so treat the dependent artifact as
  # present wherever the SOURCE artifact is present. In-memory only — no DB write.
  # No-op for non-reuse projects.
  defp with_reuse_presence(artifact, %{artifact_source_slug: src_slug}) when is_binary(src_slug) and src_slug != "" do
    case source_artifact_present_on(src_slug, Map.get(artifact, :artifact_hash)) do
      [] ->
        artifact

      src_servers ->
        merged = Enum.uniq((Map.get(artifact, :present_on_servers) || []) ++ src_servers)
        %{artifact | present_on_servers: merged}
    end
  end

  defp with_reuse_presence(artifact, _project), do: artifact

  defp source_artifact_present_on(src_slug, hash) when is_binary(hash) do
    with {:ok, %Project{id: src_pid}} <-
           Project.by_slug(src_slug, authorize?: false, not_found_error?: false),
         {:ok, %BuildArtifact{present_on_servers: servers}} when is_list(servers) <-
           BuildArtifact.for_hash(src_pid, hash, authorize?: false, not_found_error?: false) do
      servers
    else
      _ -> []
    end
  end

  defp source_artifact_present_on(_src_slug, _hash), do: []

  defp check_artifact_ready(%{status: :ready}), do: :ok
  defp check_artifact_ready(_), do: {:error, :artifact_not_ready}

  defp check_artifact_present(%{present_on_servers: servers}, %{name: server_name}) when is_list(servers) do
    if server_name in servers do
      :ok
    else
      {:error, :artifact_not_present}
    end
  end

  defp check_artifact_present(_, _), do: {:error, :artifact_not_present}

  # Architecture doc §5: "if artifact not present_on this server:
  # trigger distribution; do nothing else this tick".
  #
  # This wraps `check_artifact_present` and, when the artifact is on
  # *another* known server, RPCs that source's Fusebox to push the file
  # to the target's Fusebox. On success, marks the BuildArtifact row
  # `present_on` the target so the next reconciler tick passes pre-flight
  # without re-distributing. The function still returns
  # `{:error, :distributing}` for THIS tick — the deploy proceeds only
  # after present_on is observed at the start of the next evaluation.
  defp ensure_artifact_present(artifact, server, opts) do
    case check_artifact_present(artifact, server) do
      :ok ->
        :ok

      {:error, :artifact_not_present} ->
        case dispatch_distribution(artifact, server, opts) do
          {:ok, source_server_name} ->
            Logger.info(
              "Actuators.Fusebox dispatched artifact distribution project=#{artifact_project_id(artifact)} from=#{source_server_name} to=#{name(server)} hash=#{short(artifact_hash(artifact))}"
            )

            {:error, :distributing}

          {:error, reason} ->
            Logger.warning(
              "Actuators.Fusebox could not dispatch distribution project=#{artifact_project_id(artifact)} target=#{name(server)} reason=#{inspect(reason)}"
            )

            {:error, :artifact_not_present}
        end
    end
  end

  defp artifact_project_id(artifact), do: Map.get(artifact, :project_id, "?")
  defp artifact_hash(artifact), do: Map.get(artifact, :artifact_hash, "?")

  defp dispatch_distribution(%{present_on_servers: sources, artifact_hash: hash} = artifact, target_server, opts)
       when is_list(sources) and sources != [] do
    target_name = target_server.name

    case Enum.reject(sources, &(&1 == target_name)) do
      [] ->
        {:error, :no_source_server}

      candidates ->
        try_sources(candidates, artifact, hash, target_server, target_name, opts)
    end
  end

  defp dispatch_distribution(_artifact, _target_server, _opts), do: {:error, :no_source_server}

  # Try each candidate source in turn rather than only the head.
  #
  # This took ops_center and blog down on a compute host for ~20 minutes on 2026-08-21.
  # `present_on_servers` read ["server6", "server4"]; a build host was listed but did
  # not hold the file (build_agent runs there while staging to the host named by
  # FUSEBOX_DEFAULT_NODE), so distribution picked the head, failed, and returned
  # `:artifact_not_present` — with a compute host, which had the file, sitting one
  # element away in the same list. Both swaps stalled at `swap_start_new` and
  # paged.
  #
  # A source list is a set of CLAIMS, and a claim can be wrong: a host can be
  # unreachable, reaped, or simply mis-registered. Giving up on the first bad one
  # throws away the redundancy the list exists to provide. Errors are collected
  # so the log names every source tried and why each failed, instead of
  # reporting only the last.
  defp try_sources(candidates, artifact, hash, target_server, target_name, opts) do
    Enum.reduce_while(candidates, {:error, {:no_usable_source, []}}, fn source_name, {:error, {_, errs}} ->
      case distribute_from(source_name, artifact, hash, target_server, target_name, opts) do
        :ok ->
          {:halt, {:ok, source_name}}

        {:error, reason} ->
          Logger.warning(
            "Actuators.Fusebox distribution source #{source_name} unusable for " <>
              "#{short(hash)} -> #{target_name}: #{inspect(reason)}"
          )

          {:cont, {:error, {:no_usable_source, [{source_name, reason} | errs]}}}
      end
    end)
  end

  defp distribute_from(source_name, artifact, hash, target_server, target_name, opts) do
    with {:ok, source_node} <- resolve_node(%{name: source_name}),
         {:ok, target_node} <- resolve_node(target_server),
         :ok <- check_node_reachable(source_node),
         :ok <- check_node_reachable(target_node),
         {:ok, slug} <- artifact_slug(artifact),
         :ok <- distribute_via_rpc(source_node, slug, hash, target_node, opts),
         :ok <- mark_present_on(artifact, target_name) do
      :ok
    else
      # (the old `other ->` clause was unreachable: every step in the with-chain
      # fails with {:error, _} tuples — Elixir 1.20's type system flags it)
      {:error, _} = err -> err
    end
  end

  # B-278 #3: distribute REUSE-project artifacts under the SOURCE slug. A
  # dependent project (`artifact_source_slug`, e.g. example_app_build reusing
  # example_app) has no tarball of its own — the file lives under the source slug
  # (`artifacts/example_app/<hash>.tar.gz`). Locating it by the dependent slug
  # `artifacts/example_app_build/<hash>` finds nothing on the source host, so
  # distribution to a host lacking the source (a build host) failed `:artifact_not_present`
  # and every example_app_build pin advance needed a hand-copy. Using the source slug
  # finds the file on the source and lands it at the canonical source-slug path on
  # the target, where fusebox `apply_version` (B-273) auto-links the dependent.
  defp artifact_slug(artifact) do
    case Map.get(artifact, :project_id) do
      nil ->
        {:error, :no_project_id}

      project_id ->
        case Ash.get(Project, project_id, authorize?: false) do
          {:ok, %{artifact_source_slug: src}} when is_binary(src) and src != "" -> {:ok, src}
          {:ok, %{slug: slug}} -> {:ok, slug}
          {:error, _} = err -> err
        end
    end
  end

  defp distribute_via_rpc(source_node, slug, hash, target_node, opts) do
    # `distribute_artifact` returns `{:ok, %{size: bytes}}` — the
    # generic `rpc_call/5` only knows `:ok`, so we hit `:rpc.call/5`
    # directly here to keep the size info legible (and to avoid wrapping
    # the success tuple in `{:error, {:unexpected, _}}`).
    #
    # `opts` is forwarded to `Fusebox.ControlPlane.distribute_artifact`,
    # critically for `:extension` so bare-metal projects find the
    # `<hash>.tar.gz` artifact instead of looking for a non-existent
    # `<hash>.ext4`.
    case :rpc.call(
           source_node,
           @rpc_module,
           :distribute_artifact,
           [slug, hash, target_node, opts],
           @timeout_apply_version
         ) do
      {:ok, _info} -> :ok
      :ok -> :ok
      {:error, _} = err -> err
      {:badrpc, reason} -> {:error, {:rpc, reason}}
      other -> {:error, {:unexpected_distribute_result, other}}
    end
  end

  defp mark_present_on(artifact, target_name) do
    case BuildArtifact.mark_present_on(artifact, %{server_name: target_name}, authorize?: false) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  # B-110 #2: kernel reality just contradicted the DB (manifest §1.4).
  # Fusebox reports the artifact file is missing on this server even
  # though `present_on_servers` claimed it was there — so the pre-flight
  # gate passed and we never dispatched distribution, wedging the swap.
  # Remove this server from `present_on_servers` so the NEXT tick's
  # `ensure_artifact_present` sees it absent and auto-dispatches
  # distribution. Closes the loop between Fusebox inventory scans
  # (B-110 #1 handles the periodic-scan direction). The result is passed
  # through unchanged — the swap still records this tick's failure.
  @doc false
  # Public only for unit testing the DB side-effect (the RPC success/error
  # path is unreachable from this repo — no fusebox node on the test host).
  def heal_if_artifact_missing({:error, :artifact_not_on_disk} = result, artifact, server) do
    existing = Map.get(artifact, :present_on_servers, []) || []
    server_name = name(server)

    if server_name in existing do
      updated = List.delete(existing, server_name)

      case BuildArtifact.update(artifact, %{present_on_servers: updated}, authorize?: false) do
        {:ok, _} ->
          Logger.warning(
            "Actuators.Fusebox: #{server_name} reported #{short(artifact_hash(artifact))} not on disk — removed from present_on_servers; distribution will re-dispatch next tick (B-110)"
          )

        {:error, reason} ->
          Logger.warning("B-110 present_on_servers self-heal failed: #{inspect(reason)}")
      end
    end

    result
  end

  def heal_if_artifact_missing(result, _artifact, _server), do: result

  defp check_node_reachable(node) do
    # Best-effort cookie + connect setup before pinging. The
    # FirecrackerManager helper sets the shared Fusebox cookie if one
    # is configured; without that, ping always pangs in production.
    FirecrackerManager.ensure_fusebox_cookie(node)

    case Node.ping(node) do
      :pong -> :ok
      :pang -> {:error, :node_unreachable}
    end
  end

  ## RPC

  defp rpc_call(node, module, function, args, timeout) do
    case :rpc.call(node, module, function, args, timeout) do
      :ok ->
        :ok

      # Idempotence per manifest §3.4.1: `start_vm_for_version` of an
      # already-running VM at the same hash must be a no-op. Two
      # observed shapes:
      #   * legacy `apply_version` returned the bare tuple
      #   * the new phased `start_vm_for_version` runs start_app inside
      #     a `with` chain, so an already-registered app supervisor
      #     surfaces as `{:error, {:already_started, pid}}`.
      # Both mean "the VM exists at this hash and the supervisor is up";
      # the next phase (`swap_health_check_new`) independently verifies
      # the app is actually serving.
      {:already_started, _pid} ->
        :ok

      {:error, {:already_started, _pid}} ->
        :ok

      {:error, reason} ->
        {:error, reason}

      {:badrpc, :timeout} ->
        {:error, :timeout}

      {:badrpc, reason} ->
        {:error, {:rpc, scrub_crash_args(reason)}}

      other ->
        {:error, {:unexpected, other}}
    end
  end

  @doc false
  # A remote crash (`{:EXIT, {reason, stacktrace}}`) carries every call's
  # ARGUMENTS in its stacktrace, and our RPC arguments include secrets (boot
  # tokens, the resolved secret bundle). Callers `inspect` the reason into
  # logs, which land in VictoriaLogs, readable through get_logs. On
  # 2026-11-24/25 that put the fleet SSH CA key and other bundle secrets in the
  # logs. Keep module/function/arity and location, drop the arguments.
  def scrub_crash_args({m, f, args, loc}) when is_atom(m) and is_atom(f) and is_list(args) and is_list(loc),
    do: {m, f, length(args), loc}

  def scrub_crash_args(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&scrub_crash_args/1) |> List.to_tuple()

  def scrub_crash_args(list) when is_list(list), do: Enum.map(list, &scrub_crash_args/1)
  def scrub_crash_args(other), do: other

  ## Helpers

  defp replica_servers(%{replica_servers: servers}) when is_list(servers), do: servers
  defp replica_servers(_), do: []

  defp source_ref(%{source_ref: ref}) when is_binary(ref), do: ref
  defp source_ref(_), do: nil

  defp log_rpc(action, node, project, server) do
    Logger.info("Actuators.Fusebox rpc=#{action} node=#{node} project=#{slug(project)} server=#{name(server)}")
  end

  defp log_outcome(result, action, project, server) do
    case result do
      :ok ->
        Logger.info("Actuators.Fusebox #{action} ok project=#{slug(project)} server=#{name(server)}")

      {:error, reason} ->
        Logger.warning(
          "Actuators.Fusebox #{action} error project=#{slug(project)} server=#{name(server)} reason=#{inspect(reason)}"
        )
    end

    result
  end

  defp slug(%{slug: s}), do: s
  defp slug(_), do: "?"

  defp name(%{name: n}), do: n
  defp name(_), do: "?"

  defp short(nil), do: "—"
  defp short(s) when is_binary(s), do: String.slice(s, 0, 12)

  # B-051: extract HAProxy domains from the project. Accepts a single
  # domain string or a list; always returns a list for HAProxy.
  # The swap's `haproxy_converge` registers `be_<slug>` from these domains and
  # (via register_service's prune_other_backend_files) drops any other snippet
  # declaring the same backend — including the HAProxyDeriver's full-domain
  # per-server snippet. So this MUST carry the FULL domain set: primary `domain`
  # PLUS additional `domains`, exactly as HAProxyConfigSync.all_domains/1 does.
  # Returning only the primary made every example_app swap rewrite be_example_app with
  # just app.example.com, dropping api./mta-sts.app.example.com → 503 at the edge while
  # the apex served fine (the 2026-06-13 and 2026-07-11 incidents). B-051 (health
  # config) + this domain fix.
  @doc false
  def project_domains(project) do
    primary =
      case Map.get(project, :domain) do
        d when is_list(d) -> d
        d when is_binary(d) and d != "" -> [d]
        _ -> []
      end

    Enum.uniq(primary ++ (Map.get(project, :domains) || []))
  end
end

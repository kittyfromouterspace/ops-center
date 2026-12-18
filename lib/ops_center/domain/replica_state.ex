defmodule OpsCenter.Domain.ReplicaState do
  @moduledoc """
  Observed reality of one (project, server) replica.

  Self-reported by the running VM via heartbeat. The reconciler reads this
  and compares to `ProjectIntent` to decide whether to act.

  See `docs/future-architecture.md`.

  Mutated by:
    * VM heartbeat ingestion (Fusebox -> OpsCenter PubSub -> upsert)
    * Stale watchdog (marks `:down` after 2x missed heartbeat interval)
    * Reconciler (writes `vm_name` when starting a new VM; clears on stop)

  Never mutated by deploy logic. Heartbeats are the source of truth.
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Ash.Query

  postgres do
    table "replica_states"
    repo OpsCenter.Repo
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :for_project, args: [:project_id]
    define :for_replica, args: [:project_id, :server_id]
    define :create
    define :update
    define :destroy
    define :record_heartbeat
    define :mark_apply_attempted, args: [:project_id, :server_id, {:optional, :placement_name}]
    define :mark_down, args: [:project_id, :server_id]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :project_id,
        :server_id,
        :placement_name,
        :vm_name,
        :observed_version,
        :observed_config_hash,
        :health,
        :cluster_peers,
        :last_heartbeat_at,
        :metadata,
        :disk_used_mb,
        :disk_total_mb,
        :mem_used_mb,
        :mem_total_mb,
        :mem_available_mb,
        :migrations_pending
      ]
    end

    update :update do
      accept [
        :vm_name,
        :observed_version,
        :observed_config_hash,
        :health,
        :cluster_peers,
        :last_heartbeat_at,
        :last_apply_attempted_at,
        :metadata,
        :disk_used_mb,
        :disk_total_mb,
        :mem_used_mb,
        :mem_total_mb,
        :mem_available_mb,
        :migrations_pending
      ]
    end

    # NOTE: the :advance_swap_phase, :record_swap_error, and
    # :clear_swap_residuals actions were removed 2026-05-25 as part of
    # B-012. Swap state moved to its own resource — see
    # OpsCenter.Domain.SwapAttempt for the lifecycle actions
    # (:start, :advance_phase, :record_error, :end_attempt).

    create :record_heartbeat do
      accept [
        :project_id,
        :server_id,
        # B-396: identity column (default "default"); NOT in upsert_fields — a
        # placement's name never changes for a given row.
        :placement_name,
        :vm_name,
        :beam_node_name,
        # B-284: in-VM-only heartbeat timestamp (see attribute + upsert_fields)
        :app_last_heartbeat_at,
        # B-982: host-side app-liveness attestation (Fusebox-pump-only)
        :app_probe_status,
        :app_probe_at,
        :observed_version,
        :observed_config_hash,
        :observed_ip,
        :health,
        :cluster_peers,
        :last_heartbeat_at,
        :metadata,
        # B-052: in-VM resource telemetry
        :disk_used_mb,
        :disk_total_mb,
        :mem_used_mb,
        :mem_total_mb,
        # B-149: guest MemAvailable (truer VM memory-pressure signal)
        :mem_available_mb,
        # B-103: schema-migration lag
        :migrations_pending,
        # B-387: in-VM self-drain status
        :draining,
        :drain_safe,
        # B-117: host-side cgroup VM resource telemetry (Fusebox-written)
        :cgroup_mem_used_mb,
        :cgroup_mem_limit_mb,
        :cgroup_mem_peak_mb,
        :cgroup_mem_anon_mb,
        :cgroup_mem_file_mb,
        :cgroup_cpu_usage_usec,
        :cgroup_io_read_bytes,
        :cgroup_io_write_bytes,
        # B-117 Phase 2.5: PSI pressure + oom_kill
        :psi_cpu_some_avg10,
        :psi_mem_some_avg10,
        :psi_io_some_avg10,
        :cgroup_oom_kill,
        # B-608: in-VM liveness verdict (app_status + detail). Observe-only;
        # the controller sets them only from in-VM heartbeats.
        :app_status,
        :liveness,
        # B-656: bytes of local staged data not yet durable-in-S3 (in-VM only, like
        # app_status — the Fusebox pump omits it). The disk-pressure backstop gates
        # a recycle on this so it never destroys un-flushed data.
        :undurable_bytes
      ]

      upsert? true
      upsert_identity :unique_per_replica

      # observed_ip MUST be in upsert_fields. Phase 2 (commit 0906c24) added
      # it to `accept` only, which silently dropped the field on every update
      # because record_heartbeat is an upsert action — Ash only writes the
      # listed `upsert_fields` when the row already exists. The receiving
      # controller already guards "in-VM heartbeats omit observed_ip → don't
      # clobber" via maybe_put (heartbeat_controller.ex), so putting it here
      # is safe; missing keys never reach the changeset. Discovered during
      # 2026-05-19 incident recovery when Fusebox was sending observed_ip
      # post-upgrade but the DB column stayed nil — manifest §4 invariant 1
      # (single source of truth per field) was structurally honoured but the
      # writer was silently no-op'd.
      upsert_fields [
        :vm_name,
        :beam_node_name,
        # B-284: in-VM-only heartbeat timestamp. In upsert_fields (not accept-
        # only) so it's written on every in-VM heartbeat update, not just create
        # — the observed_ip lesson above. The controller only includes it for
        # in-VM heartbeats, so a Fusebox pump heartbeat never clobbers it.
        :app_last_heartbeat_at,
        # B-982: host-side app-liveness attestation. In upsert_fields for the
        # same reason — accept-only is silently dropped on upsert (the
        # observed_ip lesson). The controller includes these ONLY on a Fusebox
        # pump heartbeat that actually carried a fresh reading, so an in-VM
        # heartbeat never clobbers them and a stale prober lets them age out.
        :app_probe_status,
        :app_probe_at,
        :observed_version,
        :observed_config_hash,
        :observed_ip,
        :health,
        :last_heartbeat_at,
        :metadata,
        # B-052: in-VM resource telemetry
        :disk_used_mb,
        :disk_total_mb,
        :mem_used_mb,
        :mem_total_mb,
        # B-149: guest MemAvailable (upsert_fields — see observed_ip note
        # above; accept-only is silently dropped on upsert)
        :mem_available_mb,
        # B-103: schema-migration lag (upsert_fields — see observed_ip
        # note above; accept-only is silently dropped on upsert)
        :migrations_pending,
        # B-387: in-VM self-drain status (upsert_fields — written on every in-VM
        # heartbeat update; the Fusebox pump + non-draining VMs omit them, so
        # maybe_put never clobbers the outgoing VM's drain_safe).
        :draining,
        :drain_safe,
        # B-117: host-side cgroup VM resource telemetry (Fusebox-written).
        # In upsert_fields so they're written on every heartbeat update, not
        # just initial create (the observed_ip lesson above).
        :cgroup_mem_used_mb,
        :cgroup_mem_limit_mb,
        :cgroup_mem_peak_mb,
        :cgroup_mem_anon_mb,
        :cgroup_mem_file_mb,
        :cgroup_cpu_usage_usec,
        :cgroup_io_read_bytes,
        :cgroup_io_write_bytes,
        # B-117 Phase 2.5: PSI pressure + oom_kill
        :psi_cpu_some_avg10,
        :psi_mem_some_avg10,
        :psi_io_some_avg10,
        :cgroup_oom_kill,
        # B-608: liveness verdict written on every in-VM heartbeat update (the
        # observed_ip lesson — accept-only is silently dropped on upsert). The
        # Fusebox pump omits them, so maybe_put never clobbers.
        :app_status,
        :liveness,
        # B-656: un-durable staged bytes (in-VM only; pump omits).
        :undurable_bytes
      ]
    end

    update :update_cluster_peers do
      accept [:cluster_peers]
    end

    read :for_project do
      argument :project_id, :uuid, allow_nil?: false
      filter expr(project_id == ^arg(:project_id))
    end

    read :for_replica do
      argument :project_id, :uuid, allow_nil?: false
      argument :server_id, :uuid, allow_nil?: false
      get? true
      filter expr(project_id == ^arg(:project_id) and server_id == ^arg(:server_id))
    end

    action :mark_down, :string do
      argument :project_id, :uuid, allow_nil?: false
      argument :server_id, :uuid, allow_nil?: false

      run fn input, _context ->
        pid = input.arguments.project_id
        sid = input.arguments.server_id

        query =
          Ash.Query.filter(__MODULE__, project_id == ^pid and server_id == ^sid)

        case Ash.read_one(query, authorize?: false) do
          {:ok, nil} ->
            {:error, "no replica state row"}

          {:ok, replica} ->
            replica
            |> Ash.Changeset.for_update(:update, %{health: :down})
            |> Ash.update(authorize?: false)

            {:ok, "replica marked down"}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end

    # Stamp `last_apply_attempted_at` after the actuator successfully
    # invokes a deploy primitive for this replica. Used by the
    # reconciler's `:bare_metal_in_flight` cool-down so we don't
    # re-fire apply_version every tick while the host is restarting.
    action :mark_apply_attempted, :string do
      argument :project_id, :uuid, allow_nil?: false
      argument :server_id, :uuid, allow_nil?: false

      # B-2023: placement-scoped. Keyed only by (project, server), a host with
      # two co-located placements (example_app web `default` + `ingest` on
      # a compute host) made `read_one` fail with MultipleResults, so the B-1615
      # pre-stamp was never written there — the rolling gate then saw the
      # peer as ready mid-restart and both web replicas restarted together
      # (app.example.com 503, 2026-10-13 15:50 UTC).
      argument :placement_name, :string, allow_nil?: true

      run fn input, _context ->
        pid = input.arguments.project_id
        sid = input.arguments.server_id
        name = input.arguments[:placement_name] || "default"

        query =
          Ash.Query.filter(
            __MODULE__,
            project_id == ^pid and server_id == ^sid and placement_name == ^name
          )

        case Ash.read_one(query, authorize?: false) do
          {:ok, nil} ->
            # No replica row yet (first deploy of this project on this
            # server). Create one so the cool-down still applies on the
            # next tick.
            __MODULE__
            |> Ash.Changeset.for_create(:create, %{
              project_id: pid,
              server_id: sid,
              placement_name: name,
              last_apply_attempted_at: DateTime.utc_now()
            })
            |> Ash.create(authorize?: false)

            {:ok, "replica row created with apply timestamp"}

          {:ok, replica} ->
            replica
            |> Ash.Changeset.for_update(:update, %{last_apply_attempted_at: DateTime.utc_now()})
            |> Ash.update(authorize?: false)

            {:ok, "replica apply timestamp updated"}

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
      authorize_if relates_to_actor_via([:project, :memberships, :user])
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action([
             :record_heartbeat,
             :mark_down,
             :advance_swap_phase,
             :record_swap_error,
             :clear_swap_residuals
           ]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    # B-396 (manifest §1.7 / §5.1 #32d): the placement label that distinguishes
    # co-located same-slug VMs on ONE host (e.g. "web" vs "ingest" on a compute host).
    # Part of the observed identity `(project_id, server_id, placement_name)`, so
    # two VMs of one project on one host are two distinct observed rows. Single
    # writer: Fusebox.HeartbeatPump (B-407) via the heartbeat `placement_name`
    # key. Absent → "default", so single-VM projects keep exactly one row per
    # (project, server) and are byte-identical to the pre-re-key shape.
    attribute :placement_name, :string do
      default "default"
      allow_nil? false
      public? true

      description ~s{Placement label within (project, server) — "default" for a single-VM project (B-396).}
    end

    attribute :vm_name, :string do
      description """
      Firecracker instance name currently up for this replica, e.g. `ops-center-0efe0014c623`.
      Single writer: Fusebox.HeartbeatPump (manifest §4 invariant 1).
      """

      public? true
    end

    attribute :observed_version, :string do
      description """
      sha256 hex of the artifact the VM reports running.
      Single writer: Fusebox.HeartbeatPump (manifest §4 invariant 1).
      """

      public? true
    end

    attribute :observed_config_hash, :string do
      description """
      sha256 hex of the env+secrets the VM actually loaded.
      Single writer: Fusebox.HeartbeatPump (manifest §4 invariant 1).
      """

      public? true
    end

    attribute :health, :atom do
      constraints one_of: [:ok, :degraded, :down, :unknown, :divergent]
      default :unknown
      allow_nil? false
      public? true

      description """
      Aggregate health signal for this replica.
      Writers: OpsCenter.Runtime.HeartbeatSender (in-VM, sets :ok / :degraded),
      OpsCenter.Jobs.HeartbeatWatchdog (degrades to :down when heartbeats stop),
      and HeartbeatController identity-divergence gate (sets :divergent when
      vm_name hex ≠ observed_version hex, per B-015).
      """
    end

    attribute :cluster_peers, {:array, :string} do
      description """
      Erlang node names this VM reports being clustered with.
      Single writer: OpsCenter.Runtime.HeartbeatSender (in-VM heartbeat). The
      host-side Fusebox.HeartbeatPump explicitly OMITS this key — manifest §3.3.
      """

      default []
      public? true
    end

    attribute :last_heartbeat_at, :utc_datetime_usec do
      description """
      Most recent heartbeat receipt for this replica.
      Writers: HeartbeatController on every accepted POST /api/internal/heartbeat
      (from either Fusebox.HeartbeatPump or OpsCenter.Runtime.HeartbeatSender).
      """

      public? true
    end

    attribute :last_apply_attempted_at, :utc_datetime_usec do
      description """
      When the actuator most recently invoked apply_version for this replica.
      Used by the reconciler to suppress re-firing for bare-metal projects
      whose self-restart takes longer than one tick.
      Single writer: Actuators.Fusebox on successful primitive dispatch.
      """

      public? true
    end

    # NOTE: the swap_phase, swap_target_version, swap_old_version,
    # last_swap_error, and last_swap_phase_at attributes were removed
    # 2026-05-25 as part of B-012. Swap state moved to its own resource
    # — see OpsCenter.Domain.SwapAttempt. This resource is now purely
    # heartbeat facts (single writer: Fusebox.HeartbeatPump + the
    # in-VM OpsCenter.Runtime.HeartbeatSender). Manifest §4 invariant 1
    # is now trivially satisfied: there are no swap-control writers
    # of ReplicaState columns.

    attribute :observed_ip, :string do
      description """
      The VM's fc-bridge IP as self-reported by Fusebox.HeartbeatPump.
      Single writer: Fusebox.HeartbeatPump (manifest §4 invariant 1).
      """

      public? true
    end

    attribute :beam_node_name, :string do
      description """
      BEAM node name self-reported by the in-VM OpsCenter.Runtime.HeartbeatSender,
      e.g. `ops_center_0efe0014c623@10.10.1.108`.
      Single writer: in-VM heartbeats (HeartbeatController captures it from the
      `vm_name` param when `observed_version` is absent — per manifest §3.3).
      Used by the B-015 identity-divergence gate to verify the in-VM BEAM's
      artifact hex matches the Fusebox-reported artifact hash.
      """

      public? true
    end

    attribute :app_last_heartbeat_at, :utc_datetime_usec do
      description """
      B-284: when the IN-VM HeartbeatSender last posted — i.e. proof the
      application (not just the firecracker VM) is alive. Distinct from
      `last_heartbeat_at`, which the Fusebox host pump also bumps whenever the VM
      process is up, so the pump can report `health=ok` for a VM whose app died
      (start_app failed mid-migrate; crash loop). Single writer: the
      HeartbeatController, ONLY on in-VM heartbeats (`observed_version` absent).
      Nil = this replica has never posted an in-VM heartbeat (pump-only project),
      in which case the reconciler's no-false-converge guard is skipped so such a
      project is never deadlocked.
      """

      public? true
    end

    # B-982: the HOST's answer to "is this app serving?", measured by
    # `Fusebox.AppLivenessProbe` straight down the fc-bridge — no HAProxy, no
    # DNS, no `/etc/hosts`. Single writer: the HeartbeatController, ONLY from
    # Fusebox pump heartbeats (the in-VM sender omits it, so maybe_put never
    # clobbers). The mirror image of `app_last_heartbeat_at`, which only the
    # guest writes and which travels the coupled path.
    attribute :app_probe_status, :string do
      description """
      B-982: host-side app-liveness attestation. "ok" (the app answered 2xx/3xx
      on its health path), "http_error" (answered, but not healthily),
      "unreachable" (refused/timed out), "no_ip" (the host has no address for
      the VM). Nil = no attestation — an older fusebox, a disabled prober, or a
      reading too stale to be evidence — in which case every consumer falls back
      to its pre-B-982 behaviour.

      This is NOT a second source of truth for "the app is alive". The guest
      heartbeat (`app_last_heartbeat_at`) remains the sole positive authority:
      nothing here can make a replica `:converged` or satisfy the B-284 guard.
      The reconciler admits it in exactly one direction — it may REFUTE a
      `:dead` verdict, never assert one — because on 2026-08-07 a single stale
      HAProxy backend silenced all six guests on a compute host at once and the control
      plane read the silence as six dead applications.
      """

      public? true
    end

    attribute :app_probe_at, :utc_datetime_usec do
      description """
      B-982: when `app_probe_status` was last reported. Stamped by the
      HeartbeatController at ingestion, only when the pump actually sent a
      reading — fusebox OMITS the field once its cached reading ages past its
      freshness bound, so this clock stops advancing and any consumer requiring
      a RECENT attestation stops honouring it. That is what prevents a wedged or
      dead prober from pinning a stale "the app is fine" over an app that has
      since died.
      """

      public? true
    end

    attribute :metadata, :map do
      description """
      Free-form per-replica metadata (debug tags, operator notes).
      No single writer; treat as advisory. Anything load-bearing belongs in
      a typed attribute, not here.
      """

      default %{}
      public? true
    end

    # B-608 (EPIC B-607): the in-VM liveness VERDICT. Single writer: the
    # HeartbeatController, ONLY from in-VM heartbeats (the Fusebox pump omits
    # them, so maybe_put never clobbers). OBSERVE-ONLY — persisted + surfaced,
    # but the reconciler does not act on it yet (B-610 will).
    attribute :app_status, :string do
      description """
      In-VM self-assessed liveness verdict: "ok" | "degraded". Distinct from
      `health` (which the Fusebox pump also sets from VM-process presence) and
      from `app_last_heartbeat_at` (a wall-clock pulse). "degraded" means the app
      is beating but not able to make progress — DB unreachable / pool exhausted,
      or an Oban producer that can't be queried (supervisor wedged). Nil = the
      node runs a ops_center_runtime without the B-608 liveness callback (backward-
      compatible). See ExampleApp.Liveness.
      """

      public? true
    end

    attribute :undurable_bytes, :integer do
      description """
      B-656: bytes of local staged data (api-cache parquet) this VM has NOT yet
      confirmed durable-in-S3 — reported by the app's ParquetReclaimSweeper on the
      in-VM heartbeat (the Fusebox pump omits it). `0` = everything the app stages
      is safely in S3, so a fresh-rootfs recycle would lose nothing. Nil = the node
      runs no such reporter (backward-compatible; treated as unknown → NOT
      recycle-safe). The DiskPressureConverger gates a recycle on this.
      """

      public? true
    end

    attribute :liveness, :map do
      description """
      B-608 liveness detail behind `app_status` (advisory data, for validation +
      dashboards): db_ok, db_probe_ms, run_queue, producers_ok, owned_running
      (per-queue running counts), owned_backlog. Shape may evolve; nothing keys
      off individual fields until B-610 promotes specific ones.
      """

      public? true
    end

    # B-052: VM resource telemetry — single writer is the in-VM
    # OpsCenter.Runtime.HeartbeatSender. Fusebox.HeartbeatPump (host-side)
    # deliberately omits these — it can't see inside the VM filesystem
    # without an SSH round-trip. Per manifest §1.4 the in-VM agent is
    # the authoritative source for in-VM state.
    attribute :disk_used_mb, :integer do
      description "Rootfs disk usage in MB, self-reported by in-VM heartbeat."
      public? true
    end

    attribute :disk_total_mb, :integer do
      description "Rootfs total disk size in MB, self-reported by in-VM heartbeat."
      public? true
    end

    attribute :mem_used_mb, :integer do
      description "BEAM memory usage in MB, self-reported by in-VM heartbeat via :memsup."
      public? true
    end

    attribute :mem_total_mb, :integer do
      description "Total VM memory in MB, self-reported by in-VM heartbeat via :memsup."
      public? true
    end

    # B-149: guest `MemAvailable` (from the guest's /proc/meminfo) in MB — what
    # the guest could allocate without reclaim thrashing. The truer guest
    # memory-pressure signal than `mem_total - mem_used`. Single writer: the
    # in-VM OpsCenter.Runtime.HeartbeatSender (guest-only fact; the Fusebox pump omits
    # it — cgroup/PSI is its lane). nil = app hasn't reported (older
    # ops_center_runtime, non-/proc host, or read failure); never clobbered by a
    # Fusebox heartbeat. Distinct from host-charged `cgroup_mem_*` (B-117).
    attribute :mem_available_mb, :integer do
      description "Guest MemAvailable in MB (/proc/meminfo), self-reported by in-VM heartbeat (B-149)."
      public? true
    end

    # B-103: schema-migration lag. A replica serving with
    # migrations_pending > 0 runs code ahead of its DB schema — the
    # 2026-06-06 cafemanager class (6 un-run migrations 500'd every
    # login while /health stayed green, correctly — playbook P6).
    attribute :migrations_pending, :integer do
      description """
      Count of compiled-in Ecto migrations not yet applied to the
      project's DB (:down entries from Ecto.Migrator), summed across
      the app's running repos. Single writer: the in-VM
      OpsCenter.Runtime.HeartbeatSender (B-103); Fusebox.HeartbeatPump
      omits it. nil = app hasn't reported (old lib version, non-Ecto
      app, or read failure) — treated as unknown, never alerted on.
      """

      public? true
    end

    # B-387 self-drain. Single writer: the in-VM OpsCenter.Runtime.HeartbeatSender.
    # When this VM is the OUTGOING replica (OpsCenter reflected a
    # `desired_version` ≠ its hash) it reports `draining: true` and, once the
    # host app's heavy work is idle, `drain_safe: true`. The reconciler's
    # `:drain_when_idle` rollout strategy holds `:swap_reap_old` (decision
    # `:swap_wait_idle`) until `drain_safe`. Per (project, server) ReplicaState
    # is a single row, so the in-VM sender omits `drain_safe` unless draining
    # (the runtime lib's `drain_metrics/1`) — the freshly-started NEW VM (draining=false)
    # never clobbers the outgoing VM's signal (absent-key-never-clobbers via the
    # controller's maybe_put). nil/false = not draining or unknown.
    attribute :draining, :boolean do
      public? true
    end

    attribute :drain_safe, :boolean do
      public? true
    end

    # B-117: host-side cgroup v2 VM resource consumption. Single writer:
    # Fusebox.HeartbeatPump (via Fusebox.CgroupReader, read from
    # firecracker.slice/fusebox-vm-<name>.service). The in-VM heartbeat omits
    # these — they are host-charged, not guest-visible. nil = no cgroup data yet
    # (pre-Phase-1 fusebox, or unreadable file); treated as unknown, never
    # clobbered by an in-VM heartbeat. Distinct from the guest-reported
    # `mem_used_mb` (BEAM :memsup) and `disk_*` (guest rootfs) above.
    attribute :cgroup_mem_used_mb, :integer do
      description "cgroup memory.current in MB (includes reclaimable page cache)."
      public? true
    end

    attribute :cgroup_mem_limit_mb, :integer do
      description "cgroup memory.max in MB; nil when unlimited (`max`)."
      public? true
    end

    attribute :cgroup_mem_peak_mb, :integer do
      description "cgroup memory.peak in MB (high-water mark)."
      public? true
    end

    attribute :cgroup_mem_anon_mb, :integer do
      description "cgroup memory.stat `anon` in MB — true RSS (unreclaimable); the memory-pressure signal."
      public? true
    end

    attribute :cgroup_mem_file_mb, :integer do
      description "cgroup memory.stat `file` in MB — reclaimable page cache (not pressure)."
      public? true
    end

    attribute :cgroup_cpu_usage_usec, :integer do
      description "cgroup cpu.stat `usage_usec`, cumulative. CPU percent is derived from deltas between heartbeats."
      public? true
    end

    attribute :cgroup_io_read_bytes, :integer do
      description "cgroup io.stat `rbytes` summed across devices, cumulative."
      public? true
    end

    attribute :cgroup_io_write_bytes, :integer do
      description "cgroup io.stat `wbytes` summed across devices, cumulative."
      public? true
    end

    # B-117 Phase 2.5: cgroup v2 PSI `some avg10` — % of the last 10s at least
    # one task stalled waiting on the resource. The bottleneck signal, immune to
    # the anon/cache confusion (a cache-warm VM reads ~0). Single writer:
    # Fusebox.HeartbeatPump. Drives the `/drift` pressure tile (pressure_summary/1).
    attribute :psi_cpu_some_avg10, :float do
      description "PSI cpu.pressure `some avg10` — % of last 10s stalled on CPU."
      public? true
    end

    attribute :psi_mem_some_avg10, :float do
      description "PSI memory.pressure `some avg10` — % of last 10s stalled on memory reclaim (true VM memory-pressure signal)."
      public? true
    end

    attribute :psi_io_some_avg10, :float do
      description "PSI io.pressure `some avg10` — % of last 10s stalled on IO (the md2-thrash signal)."
      public? true
    end

    attribute :cgroup_oom_kill, :integer do
      description "Cumulative memory.events `oom_kill` count — processes OOM-killed in this VM's cgroup."
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :project, OpsCenter.Domain.Project do
      allow_nil? false
      public? true
    end

    belongs_to :server, OpsCenter.Domain.Server do
      allow_nil? false
      public? true
    end
  end

  identities do
    # B-396 (manifest §5.1 #32d): the observed key gains a placement dimension so
    # two same-slug VMs can co-reside on one host. Byte-identical for single-VM
    # projects (all rows carry placement_name "default"). The record_heartbeat
    # upsert keys on this identity.
    identity :unique_per_replica, [:project_id, :server_id, :placement_name]
  end

  # B-052: computed helpers for resource usage percentages.
  # Percentages derived server-side to avoid float drift in JSON.
  @doc "Disk usage as a percentage (0..100). Returns nil if values are missing."
  def disk_pct(%{disk_used_mb: u, disk_total_mb: t}) when is_integer(u) and is_integer(t) and t > 0, do: u / t * 100

  def disk_pct(_), do: nil

  @doc """
  VM memory-pressure percentage (0..100), or nil if unknown.

  Uses the **guest-self-reported** memory (`mem_used_mb`/`mem_total_mb`).

  ## Why NOT the host cgroup (B-117 correction, 2026-06-11)

  Phase 2 briefly preferred `cgroup_mem_anon_mb/limit` here on the theory that
  `anon` excludes reclaimable cache. That is true for an ordinary process but
  **false for a Firecracker VM**: Firecracker backs the guest's entire RAM as a
  single anonymous host mapping, so the *guest's own page cache* is charged to
  the host cgroup as `anon` (not `file`), and with no balloon device freed guest
  pages are never returned to the host. Result: cgroup `anon` is a lifetime
  high-water-mark of guest RAM touched, which massively over-reports pressure —
  build_agent read 81% (10/12 GB anon) while the guest itself reported 5% (573
  MB used). The guest's view is the only accurate VM memory-pressure signal; the
  `cgroup_mem_*` fields are a *host-footprint* signal (how much host RAM the VM
  pins) for host-capacity/leak views, NOT a pressure threshold. cgroup remains
  the right source for CPU/IO (those are genuinely host-charged).
  """
  def mem_pct(%{mem_used_mb: u, mem_total_mb: t}) when is_integer(u) and is_integer(t) and t > 0, do: u / t * 100

  def mem_pct(_), do: nil

  # B-117 Phase 2.5: PSI `some avg10` stall thresholds (% of last 10s stalled).
  # Below ~5% is normal jitter; sustained ≥20% is a real bottleneck.
  @psi_warn 5.0
  @psi_crit 20.0

  @doc """
  Single-tile resource-pressure summary for a replica, from cgroup PSI.

  Returns `{level, breakdown}` where `level` is `:ok | :warn | :crit | :unknown`
  (green / amber / red / no-data) and `breakdown` carries the per-resource
  `some avg10` stall % plus the cumulative `oom_kill` count for the hover detail.

  Level is driven by the **live** PSI stall (the max across cpu/mem/io), not the
  cumulative `oom_kill` (which would pin the tile red forever after one historic
  OOM) — `oom_kill` rides along in the breakdown as context.
  """
  def pressure_summary(%{} = r) do
    cpu = r.psi_cpu_some_avg10
    mem = r.psi_mem_some_avg10
    io = r.psi_io_some_avg10
    oom = r.cgroup_oom_kill || 0

    breakdown = %{cpu: cpu, mem: mem, io: io, oom_kill: oom}

    case Enum.reject([cpu, mem, io], &is_nil/1) do
      [] -> {:unknown, breakdown}
      vals -> {level_for(Enum.max(vals)), breakdown}
    end
  end

  def pressure_summary(_), do: {:unknown, %{cpu: nil, mem: nil, io: nil, oom_kill: 0}}

  defp level_for(max) when max >= @psi_crit, do: :crit
  defp level_for(max) when max >= @psi_warn, do: :warn
  defp level_for(_), do: :ok

  # Disk/memory *utilization* thresholds (matches the prior /drift badge colors).
  @util_warn 75.0
  @util_crit 90.0

  @doc """
  Single combined resource-health summary for a replica (B-117 Phase 2.5),
  folding disk + memory *utilization* and cgroup PSI *stall* into one tile.

  Returns `{level, breakdown}` where `level` is the **worst** of the three
  dimensions (`:ok | :warn | :crit | :unknown`) and `breakdown` carries every
  value for the hover detail:

      %{disk: %, mem: %, psi_cpu: %, psi_mem: %, psi_io: %, oom_kill: n}

  Utilization (disk/mem) uses 75/90% thresholds; PSI stall uses 5/20% (see
  `pressure_summary/1`). Memory utilization is the guest-reported figure, NOT
  cgroup anon (the Firecracker trap — see `mem_pct/1`).
  """
  def resource_health(%{} = r) do
    disk = disk_pct(r)
    mem = mem_pct(r)
    {psi_level, psi} = pressure_summary(r)

    levels =
      Enum.reject([util_level(disk), util_level(mem), nilify_unknown(psi_level)], &is_nil/1)

    breakdown = %{
      disk: disk,
      mem: mem,
      psi_cpu: psi.cpu,
      psi_mem: psi.mem,
      psi_io: psi.io,
      oom_kill: psi.oom_kill
    }

    {worst_level(levels), breakdown}
  end

  def resource_health(_), do: {:unknown, %{}}

  defp util_level(nil), do: nil
  defp util_level(p) when p >= @util_crit, do: :crit
  defp util_level(p) when p >= @util_warn, do: :warn
  defp util_level(_), do: :ok

  defp nilify_unknown(:unknown), do: nil
  defp nilify_unknown(level), do: level

  defp worst_level(levels) do
    cond do
      :crit in levels -> :crit
      :warn in levels -> :warn
      :ok in levels -> :ok
      true -> :unknown
    end
  end
end

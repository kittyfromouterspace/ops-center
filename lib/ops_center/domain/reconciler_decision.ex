defmodule OpsCenter.Domain.ReconcilerDecision do
  @moduledoc """
  Audit log of decisions made (or that *would* be made) by the
  reconciler for one (project, server) replica.

  See `docs/future-architecture.md`. During shadow mode, this table is
  written on every reconciler tick but never drives an action — it lets
  operators inspect the reconciler's reasoning before we let it touch
  infrastructure.

  Once the reconciler graduates to authoritative mode, the same rows
  remain useful as an audit trail: "why did the reconciler restart this
  VM at 03:14?"
  """
  use Ash.Resource,
    otp_app: :ops_center,
    domain: OpsCenter.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Logger

  postgres do
    table "reconciler_decisions"
    repo OpsCenter.Repo

    # B-107: this table gains ~19k rows/day (ShadowRun liveness series +
    # reactive Loop decisions) and is read hot — the global
    # `sort(inserted_at: :desc) |> limit(500)` on /drift and the per-project
    # `recent_for_project` were seq-scanning 1.1M rows on the Patroni leader
    # before these indexes existed. `inserted_at` also carries the daily
    # retention prune (PruneReconcilerDecisions).
    custom_indexes do
      index [:inserted_at]
      index [:project_id, :inserted_at]
    end
  end

  code_interface do
    define :list, action: :read
    define :get, action: :read, get_by: [:id]
    define :latest_for, args: [:project_id, :server_id]
    define :latest_for_placement, args: [:project_id, :server_id, :placement_name]
    define :recent_for_project, args: [:project_id]
  end

  actions do
    defaults [:read, :destroy]

    create :record do
      accept [
        :project_id,
        :server_id,
        :placement_name,
        :decision,
        :reason,
        :desired_version,
        :observed_version,
        :desired_config_hash,
        :observed_config_hash,
        :health,
        :shadow,
        :actuator_outcome,
        :actuator_error,
        :metadata
      ]
    end

    read :latest_for do
      argument :project_id, :uuid, allow_nil?: false
      argument :server_id, :uuid, allow_nil?: false
      get? true
      filter expr(project_id == ^arg(:project_id) and server_id == ^arg(:server_id))
      prepare build(sort: [inserted_at: :desc], limit: 1)
    end

    # B-410: the latest decision for ONE placement on a host — so two co-located
    # same-slug VMs (web + ingest on a compute host) each surface their own decision.
    # latest_for/2 (above) stays the host-latest view for legacy callers.
    read :latest_for_placement do
      argument :project_id, :uuid, allow_nil?: false
      argument :server_id, :uuid, allow_nil?: false
      argument :placement_name, :string, allow_nil?: false
      get? true

      filter expr(
               project_id == ^arg(:project_id) and server_id == ^arg(:server_id) and
                 placement_name == ^arg(:placement_name)
             )

      prepare build(sort: [inserted_at: :desc], limit: 1)
    end

    read :recent_for_project do
      argument :project_id, :uuid, allow_nil?: false
      filter expr(project_id == ^arg(:project_id))
      prepare build(sort: [inserted_at: :desc], limit: 50)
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
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end

    policy action(:record) do
      authorize_if actor_attribute_equals(:platform_role, :admin)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :placement_name, :string do
      description """
      The placement label of the VM slot this decision is about (B-410), so two
      co-located same-slug VMs on one host produce distinct decision rows.
      Defaults to "default" — byte-identical for single-placement projects.
      """

      allow_nil? false
      default "default"
      public? true
    end

    attribute :decision, :atom do
      description "What the reconciler decided. Includes phased-swap phases (manifest §3.4.1)."
      allow_nil? false

      constraints one_of: [
                    :converged,
                    :apply_version,
                    :apply_config,
                    :await_artifact,
                    :await_heartbeat,
                    :await_rolling_peer,
                    # B-151 #2: reap held — reaping would strand a multi-server
                    # project with no other replica serving.
                    :await_reap_safe,
                    # B-359: HAProxy swing held — swinging this host's backend to
                    # its new VM would leave no peer actually serving in HAProxy
                    # (peer health=:ok but its backend is Layer4-down). Hold so the
                    # old VM keeps serving until a peer is HAProxy-UP.
                    :await_peer_serving,
                    # B-229 #4: deploy-coalesce window — desired_version changed
                    # very recently; hold the swap start so a burst of rapid
                    # pushes collapses into one swap instead of N.
                    :await_deploy_settle,
                    # B-428 (EPIC B-426): swap rate-limit — past the coalesce
                    # window but the last swap was < max_swap_interval ago; hold so
                    # a continuously-pushed project (agentic fleet) swaps at most
                    # once per interval, to the latest artifact, instead of once
                    # per build-paced promotion.
                    :await_swap_ratelimit,
                    # B-733: the sidecar builder has a build in flight and its
                    # swap must RECREATE (the single-writer cache zvol, B-057,
                    # cannot attach to two VMs), so starting the swap would kill
                    # a `mix compile` mid-write — truncating the shared cache and,
                    # on 2026-07-26, leaving a `schema_migrations` lock held by a
                    # session whose client was gone. Hold until the build
                    # finishes, bounded by `@build_quiesce_max_seconds` so a
                    # never-idle builder stays deployable.
                    :await_build_quiesce,
                    # B-337: steady-state self-heal of a kernel-up-but-app-dead
                    # replica (recreate the VM) + the peer-protection hold that
                    # serializes recovery one replica at a time.
                    :recreate_app_dead,
                    :await_app_recovery,
                    # B-978 (manifest §1.6, visibility before action): the
                    # app-dead verdict is only trustworthy when we can actually
                    # HEAR the app. fusebox posts telemetry + heartbeats through
                    # its own host's `be_ops_center` backend, so a dead
                    # control-plane edge on a host makes EVERY app on it look
                    # dead. `:await_reporting_path` is the third state — not
                    # `:dead`, not `:ok`, but `:unknown` — held while that
                    # reporting channel has zero healthy backends. 2026-06-25 /
                    # 2026-06-29 / 2026-08-07 were all this loop.
                    :await_reporting_path,
                    # B-978 defence in depth: the per-host recreate circuit
                    # breaker tripped — more recreates were dispatched on this
                    # host inside the window than any real fault produces. Six
                    # projects were stopped in 20 seconds on 2026-08-07. Holds
                    # and alerts instead of storming.
                    :await_recreate_breaker,
                    # B-982: the HOST says the app is answering. B-978 bounded
                    # the cascade; this removes its cause. `app_last_heartbeat_at`
                    # is written only by the guest, whose POST is pinned by
                    # `/etc/hosts` to its own host's HAProxy — so a dead backend
                    # silences every app on the host at once and "no heartbeat"
                    # stops meaning "dead". `Fusebox.AppLivenessProbe` asks the
                    # same question straight down the fc-bridge and reports it
                    # over the B-142 bypass; a fresh `ok` from there REFUTES the
                    # death verdict. It never asserts one, and it never produces
                    # `:converged` — the guest heartbeat is still missing, which
                    # is still a fault, so this holds and alerts rather than
                    # converging. Works on every host class, including
                    # several hosts where `:await_reporting_path` cannot read
                    # HAProxy and fails open.
                    :await_app_attested,
                    # B-610: verdict-driven recreate — the replica is
                    # version+config+health converged AND heartbeating, but its
                    # in-VM verdict (B-608/B-618) reports an app-side wedge the
                    # beat can't see (stalled indexer / unqueryable producer, DB
                    # up). OBSERVE-ONLY: emitted + persisted but NOT actuated (not
                    # an actuator action yet); actuation is a later gated increment.
                    :recreate_app_verdict,
                    # B-396 (manifest §1.7 / §5.1 #32c): a live replica on a server
                    # NOT in the desired set (replica_servers) should be drained +
                    # removed; the peer-protection hold (:await_unplace_safe) keeps
                    # it serving while it is the last replica with the project up.
                    :unplace,
                    :await_unplace_safe,
                    # B-396 (step 2b): drain hold — the off-set replica's HAProxy
                    # backend has not yet been deregistered/drained, so we wait
                    # before stopping the VM (drain → stop).
                    :unplace_drain,
                    :paused,
                    :no_intent,
                    :bare_metal_in_flight,
                    :swap_start_new,
                    :swap_health_check_new,
                    :swap_wait_haproxy,
                    :swap_drain,
                    # B-387/B-472: `:drain_when_idle` reap gate — the new VM is up
                    # and serving, but the reap is held until the OUTGOING VM
                    # reports `drain_safe` (finished in-flight heavy work). Emitted
                    # by the reconciler (reconciler.ex `:swap_wait_idle`); it MUST
                    # be a valid decision atom or `record` fails every tick.
                    :swap_wait_idle,
                    :swap_reap_old,
                    :swap_rollback
                  ]

      public? true
    end

    attribute :reason, :string do
      description "Free-text explanation, suitable for surfacing on the drift dashboard."
      public? true
    end

    attribute :desired_version, :string do
      public? true
    end

    attribute :observed_version, :string do
      public? true
    end

    attribute :desired_config_hash, :string do
      public? true
    end

    attribute :observed_config_hash, :string do
      public? true
    end

    attribute :health, :atom do
      constraints one_of: [:ok, :degraded, :down, :unknown, :missing]
      public? true
    end

    attribute :shadow, :boolean do
      description "True while the reconciler is in shadow mode (logging only). False once it acts."
      default true
      allow_nil? false
      public? true
    end

    attribute :actuator_outcome, :atom do
      description """
      Result of invoking the actuator: :not_attempted (shadow or no action needed), :ok, or :failed.

      One exception to read carefully (B-445 §D10): for `:swap_reap_old`, `:ok`
      means the stop was ACCEPTED FOR DISPATCH — enqueued as an
      `OpsCenter.Jobs.SwapReapWorker` job — not that the outgoing VM has
      stopped. The reap runs off-tick with its own retries. A reap that
      ultimately fails surfaces as a `discarded` Oban job, a `SwapReapWorker:
      EXHAUSTED` error log, and an `OrphanVmReaper` alert — not as `:failed`
      on this row. Every other action actuates inline, so `:ok` means done.
      """

      constraints one_of: [:not_attempted, :ok, :failed]
      default :not_attempted
      allow_nil? false
      public? true
    end

    attribute :actuator_error, :string do
      description "Inspected error term when actuator_outcome is :failed."
      public? true
    end

    attribute :metadata, :map do
      default %{}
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

  @doc """
  B-472: fail-soft audit-log writer.

  The decision table is observability-only and must never gate reconcile
  actuation. Any validation, DB, or policy failure is caught, logged as a
  warning, and returned as `{:ok, nil}` so callers can safely ignore it.
  """
  def record(attrs, opts \\ []) do
    case __MODULE__
         |> Ash.Changeset.for_create(:record, attrs, opts)
         |> Ash.create(opts) do
      {:ok, decision} ->
        {:ok, decision}

      {:error, reason} ->
        Logger.warning("ReconcilerDecision.record failed: #{inspect(reason)}")
        {:ok, nil}
    end
  rescue
    e ->
      Logger.warning("ReconcilerDecision.record raised: #{Exception.message(e)}")
      {:ok, nil}
  catch
    kind, reason ->
      Logger.warning("ReconcilerDecision.record threw #{inspect(kind)}: #{inspect(reason)}")
      {:ok, nil}
  end
end

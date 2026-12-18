defmodule OpsCenter.Monitoring.TelemetryHandler do
  @moduledoc """
  Attaches to `:telemetry` events on init and routes them to the
  appropriate monitoring agents.

  ## Events handled

  From the collector jobs (proposal §5.1):

    * `[:ops_center, :metrics, :collected]` → `SliWindow` (resource metrics)
    * `[:ops_center, :health_check, :checked]` → `SliWindow` (availability SLI)
    * `[:ops_center, :reconciler, :decided]` → `SliWindow` + `AlertManager`
    * `[:ops_center, :database, :replication_lag]` → `SliWindow` (DB SLI)

  ## Cross-node propagation

  Events are broadcast via `Phoenix.PubSub` to every node so the leader's
  `AlertManager` sees events from all nodes (proposal §11.6).

  ## Clock skew mitigation (§11.5)

  Every event carries `emitted_at` — the wall clock of the emitting node.
  When a remote event arrives, if `emitted_at` differs from local `now()`
  by more than 30 seconds, a warning is logged. Persistent skew is a
  notify-tier event (not a page) per §11.5.
  """

  use GenServer

  alias OpsCenter.Domain.IndexArtifact
  alias OpsCenter.Infrastructure.FirecrackerManager
  alias OpsCenter.Monitoring.SliWindow

  require Logger

  @telemetry_events [
    # OpsCenter-emitted events (proposal §5.1)
    [:ops_center, :metrics, :collected],
    [:ops_center, :health_check, :checked],
    [:ops_center, :reconciler, :decided],
    [:ops_center, :database, :replication_lag],
    [:ops_center, :probe, :https_result],
    # Cross-repo events (proposal §10) — arrive via either:
    #   (a) shared BEAM cluster from Fusebox over wg0, or
    #   (b) POST /api/internal/telemetry from build_agent
    # The endpoint is wired (Backlog B-005 ship); handlers attach here.
    [:fusebox, :vm, :start],
    # B-445 §A: per-sub-step timings inside start_vm_for_version. NOTE the
    # atoms in this list are what makes `String.to_existing_atom/1` in
    # InternalController.parse_event_name/1 succeed for HTTP-forwarded events
    # — an event name whose atoms exist nowhere in this VM is silently
    # dropped at ingest. Adding it here is load-bearing, not documentation.
    [:fusebox, :vm, :start_step],
    # B-445 §C9: start_app's internal phases (stop-sweep / migrate / settle /
    # daemon-spawn / beam-appear / stability), from Fusebox.VM.restart_app.
    [:fusebox, :vm, :start_app_step],
    [:fusebox, :vm, :stop],
    [:fusebox, :deploy, :step],
    [:fusebox, :host, :resources],
    [:fusebox, :rpc, :call],
    # B-094: a Meilisearch snapshot was content-addressed + distributed.
    [:fusebox, :meilisearch_snapshot, :published],
    [:build_agent, :build, :step],
    [:build_agent, :deploy, :step],
    [:build_agent, :host_daemon, :request],
    [:build_agent, :artifact, :copy],
    # B-051: PgWriter telemetry — fallback/standby_retry events
    [:build_agent, :pg_writer, :fallback],
    [:build_agent, :pg_writer, :standby_retry]
  ]

  # Log a warning if emitted_at differs from local time by this much
  @skew_warning_seconds 30

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    attach_handlers()
    {:ok, %{}}
  end

  @impl true
  def terminate(_reason, _state) do
    detach_handlers()
    :ok
  end

  ## Private

  defp attach_handlers do
    Enum.each(@telemetry_events, fn event ->
      handler_id = handler_id(event)

      case :telemetry.attach(handler_id, event, &handle_event/4, nil) do
        :ok -> :ok
        {:error, :already_exists} -> :ok
      end
    end)
  end

  defp detach_handlers do
    Enum.each(@telemetry_events, fn event ->
      :telemetry.detach(handler_id(event))
    end)
  end

  defp handler_id(event) do
    {__MODULE__, event}
  end

  # :telemetry detaches a handler for good the first time it raises, so one
  # malformed event (bad metadata from an old host, a dead dependency) would
  # silently end monitoring of that event until the node restarts. Contain
  # every failure here: log it and keep the handler attached.
  defp handle_event(event, measurements, metadata, config) do
    dispatch_event(event, measurements, metadata, config)
  rescue
    e ->
      Logger.warning("TelemetryHandler: #{inspect(event)} handler raised: #{Exception.message(e)}")

      :ok
  catch
    kind, reason ->
      Logger.warning("TelemetryHandler: #{inspect(event)} handler #{kind}: #{inspect(reason)}")
      :ok
  end

  defp dispatch_event([:ops_center, :metrics, :collected], measurements, metadata, _) do
    metadata = Map.put_new_lazy(metadata, :emitted_at, &DateTime.utc_now/0)

    SliWindow.record(:resource_metrics, metadata.server_id, measurements)
    broadcast([:ops_center, :metrics, :collected], measurements, metadata)
  end

  defp dispatch_event([:ops_center, :health_check, :checked], measurements, metadata, _) do
    metadata = Map.put_new_lazy(metadata, :emitted_at, &DateTime.utc_now/0)

    status = Map.get(metadata, :status, :unknown)
    good? = status == :passing

    SliWindow.record(:health_check, metadata.project_id, %{
      good: good?,
      response_time_ms: Map.get(measurements, :response_time_ms, 0)
    })

    broadcast([:ops_center, :health_check, :checked], measurements, metadata)
  end

  defp dispatch_event([:ops_center, :reconciler, :decided], measurements, metadata, _) do
    metadata = Map.put_new_lazy(metadata, :emitted_at, &DateTime.utc_now/0)

    SliWindow.record(:reconciler, :platform, %{
      decision: metadata.decision,
      project_id: metadata.project_id,
      server_id: metadata.server_id
    })

    broadcast([:ops_center, :reconciler, :decided], measurements, metadata)
  end

  defp dispatch_event([:ops_center, :database, :replication_lag], measurements, metadata, _) do
    metadata = Map.put_new_lazy(metadata, :emitted_at, &DateTime.utc_now/0)

    SliWindow.record(:database_replication, metadata.database_name, %{
      lag_seconds: Map.get(measurements, :lag_seconds, 0)
    })

    broadcast([:ops_center, :database, :replication_lag], measurements, metadata)
  end

  defp dispatch_event([:ops_center, :probe, :https_result], measurements, metadata, _) do
    metadata = Map.put_new_lazy(metadata, :emitted_at, &DateTime.utc_now/0)

    SliWindow.record(:public_availability, metadata.domain, %{
      good: metadata.outcome == :ok
    })

    broadcast([:ops_center, :probe, :https_result], measurements, metadata)
  end

  ## Cross-repo events (proposal §10)
  #
  # All cross-repo handlers follow the same shape: extract `outcome`
  # from metadata, treat `:ok` as good, anything else as bad. Record
  # to the appropriate SLI window, broadcast cluster-wide.

  # B-445 §A: the whole-call span, persisted as `step: :total` alongside the
  # per-sub-step rows below so `sum(parts) ≈ total` is checkable. Still routed
  # to the SLI window for the outcome series (note: `:fusebox_vm_lifecycle` is
  # not in SliWindow's @tables, so that half is currently a no-op — see the
  # VmStartStep moduledoc; the persisted row is what makes this observable).
  defp dispatch_event([:fusebox, :vm, :start], measurements, metadata, _) do
    record_vm_start_step(:total, measurements, metadata)

    route_outcome(
      [:fusebox, :vm, :start],
      :fusebox_vm_lifecycle,
      fusebox_scope(metadata),
      measurements,
      metadata
    )
  end

  # B-445 §A: one sub-step of start_vm_for_version. The step name is supplied
  # by fusebox; an unrecognised one is dropped by the resource's `one_of`
  # constraint rather than widening the enum implicitly.
  defp dispatch_event([:fusebox, :vm, :start_step], measurements, metadata, _) do
    record_vm_start_step(get_field(metadata, :step, nil), measurements, metadata)
    broadcast([:fusebox, :vm, :start_step], measurements, metadata)
  end

  # B-445 §C9: a phase INSIDE start_app. Same row shape, same table — the step
  # enum distinguishes them, so `WHERE step LIKE 'app_%'` is the decomposition
  # and `step = 'start_app'` is still its total.
  defp dispatch_event([:fusebox, :vm, :start_app_step], measurements, metadata, _) do
    record_vm_start_step(get_field(metadata, :step, nil), measurements, metadata)
    broadcast([:fusebox, :vm, :start_app_step], measurements, metadata)
  end

  defp dispatch_event([:fusebox, :vm, :stop], measurements, metadata, _),
    do: route_outcome([:fusebox, :vm, :stop], :fusebox_vm_lifecycle, fusebox_scope(metadata), measurements, metadata)

  defp dispatch_event([:fusebox, :deploy, :step], measurements, metadata, _),
    do: route_outcome([:fusebox, :deploy, :step], :deploy_step, fusebox_scope(metadata), measurements, metadata)

  defp dispatch_event([:fusebox, :host, :resources], measurements, metadata, _) do
    metadata = put_emitted_at(metadata)
    # No outcome — resource-pressure sample. Good = disk above floor.
    disk_free = get_field(measurements, :disk_free_gb, 1000)
    good? = disk_free >= 10

    SliWindow.record(:fusebox_host, get_field(metadata, :server_name, :unknown), %{
      good: good?,
      disk_free_gb: disk_free,
      vm_count: get_field(measurements, :vm_count, 0),
      memory_available_mb: get_field(measurements, :memory_available_mb, 0)
    })

    broadcast([:fusebox, :host, :resources], measurements, metadata)
  end

  defp dispatch_event([:fusebox, :rpc, :call], measurements, metadata, _),
    do: route_outcome([:fusebox, :rpc, :call], :fusebox_rpc, rpc_scope(metadata), measurements, metadata)

  # B-094: a fusebox node content-addressed + distributed a Meilisearch snapshot.
  # Record/append the IndexArtifact so the snapshot baseline + per-server presence
  # show up in the control plane (backup history + rollback targets).
  defp dispatch_event([:fusebox, :meilisearch_snapshot, :published], measurements, metadata, _) do
    metadata = put_emitted_at(metadata)
    hash = get_field(metadata, :artifact_hash, nil)
    origin = server_for_fusebox_node(get_field(metadata, :node, nil))

    # Peers that VERIFIED the distributed snapshot (sha256-checked transfer) —
    # the file is on disk there just as on the publisher. Old fusebox releases
    # (pre-2026-06-07) omit the field; default to none.
    peer_servers =
      metadata
      |> get_field(:peers_ok_nodes, [])
      |> List.wrap()
      |> Enum.map(&server_for_fusebox_node/1)

    size_bytes = get_field(measurements, :size_bytes, nil)
    cut_at = parse_cut_at(get_field(metadata, :cut_at, nil))

    if is_binary(hash), do: record_snapshot(hash, [origin | peer_servers], size_bytes, cut_at)

    broadcast([:fusebox, :meilisearch_snapshot, :published], measurements, metadata)
  end

  defp dispatch_event([:build_agent, :build, :step], measurements, metadata, _),
    do: route_outcome([:build_agent, :build, :step], :build_step, build_step_scope(metadata), measurements, metadata)

  defp dispatch_event([:build_agent, :deploy, :step], measurements, metadata, _),
    do: route_outcome([:build_agent, :deploy, :step], :deploy_step, build_step_scope(metadata), measurements, metadata)

  defp dispatch_event([:build_agent, :host_daemon, :request], measurements, metadata, _),
    do:
      route_outcome(
        [:build_agent, :host_daemon, :request],
        :host_daemon_request,
        build_step_scope(metadata),
        measurements,
        metadata
      )

  defp dispatch_event([:build_agent, :artifact, :copy], measurements, metadata, _),
    do:
      route_outcome([:build_agent, :artifact, :copy], :artifact_copy, build_step_scope(metadata), measurements, metadata)

  # B-051: PgWriter telemetry — count-based events, not outcome-based.
  # A non-zero count means the direct Postgres write path is degraded.
  defp dispatch_event([:build_agent, :pg_writer, :fallback], measurements, metadata, _) do
    metadata = put_emitted_at(metadata)
    count = get_field(measurements, :count, 1)

    SliWindow.record(:pg_writer_fallback, :build_agent, %{
      good: count == 0,
      count: count
    })

    broadcast([:build_agent, :pg_writer, :fallback], measurements, metadata)
  end

  defp dispatch_event([:build_agent, :pg_writer, :standby_retry], measurements, metadata, _) do
    metadata = put_emitted_at(metadata)

    SliWindow.record(:pg_writer_standby_retry, :build_agent, %{
      good: false,
      count: get_field(measurements, :count, 1)
    })

    broadcast([:build_agent, :pg_writer, :standby_retry], measurements, metadata)
  end

  defp route_outcome(event_name, sli, scope, measurements, metadata) do
    metadata = put_emitted_at(metadata)
    # Accept both atom (:ok) and string ("ok") outcomes — events arriving via
    # HTTP (TelemetryForwarder → /api/internal/telemetry) have string keys after
    # JSON round-trip; events arriving via direct BEAM emit have atom keys.
    outcome = get_field(metadata, :outcome, :unknown)
    good? = outcome in [:ok, "ok"]

    SliWindow.record(sli, scope, %{
      good: good?,
      duration_ms: get_field(measurements, :duration_ms, 0),
      outcome: outcome
    })

    broadcast(event_name, measurements, metadata)
  end

  # B-445 §A: persist one start_vm_for_version timing.
  #
  # Best-effort by construction. A telemetry handler runs inside the caller's
  # process (or the ingest controller's), so a raise here would take down an
  # unrelated request; and instrumentation must never be able to break the
  # thing it measures. A failure to record is logged and swallowed.
  #
  # The step name arrives as a STRING over HTTP (JSON round-trip) and as an
  # atom over direct BEAM emit. It is mapped through an explicit whitelist
  # rather than `String.to_existing_atom/1` so a fusebox that starts emitting
  # a step this ops_center does not know about is a logged no-op, not a
  # constraint violation on every swap.
  @vm_start_steps %{
    "ensure_artifact" => :ensure_artifact,
    "stop_others" => :stop_others,
    "write_env" => :write_env,
    "inject_image" => :inject_image,
    "start_vm" => :start_vm,
    "start_app" => :start_app,
    # B-445 §C9: start_app's own decomposition.
    "app_push_env" => :app_push_env,
    "app_push_token" => :app_push_token,
    "app_push_endpoint" => :app_push_endpoint,
    "app_ssh_exec" => :app_ssh_exec,
    "app_ship_log" => :app_ship_log,
    "app_stop_sweep" => :app_stop_sweep,
    "app_migrate" => :app_migrate,
    "app_migrate_settle" => :app_migrate_settle,
    "app_daemon_spawn" => :app_daemon_spawn,
    "app_beam_appear" => :app_beam_appear,
    "app_stability" => :app_stability,
    "total" => :total
  }

  defp record_vm_start_step(step, measurements, metadata) do
    # `:project_slug` is what fusebox emits since B-445; `:slug` is what the
    # pre-B-445 whole-call event used, and a buffered batch from a
    # not-yet-upgraded fusebox will still carry it. Accept either so the
    # rollout has no gap in either direction.
    slug =
      denil(get_field(metadata, :project_slug, nil)) || denil(get_field(metadata, :slug, nil))

    with {:ok, step} <- normalize_step(step),
         slug when is_binary(slug) <- slug do
      OpsCenter.Domain.VmStartStep.record(
        %{
          project_slug: slug,
          server_name: denil(get_field(metadata, :server_name, nil)),
          vm_name: denil(get_field(metadata, :vm_name, nil)),
          placement_name: denil(get_field(metadata, :placement_name, nil)) || "default",
          artifact_hash: denil(get_field(metadata, :hash, nil)),
          step: step,
          duration_ms: get_field(measurements, :duration_ms, 0),
          outcome: normalize_outcome(get_field(metadata, :outcome, :ok)),
          reason: truncate(denil(get_field(metadata, :reason, nil))),
          occurred_at: DateTime.utc_now()
        },
        authorize?: false
      )
    else
      _ -> :ok
    end
  rescue
    e ->
      Logger.warning("TelemetryHandler: could not record vm_start_step: #{Exception.message(e)}")
      :ok
  end

  defp normalize_step(step) when is_atom(step) and not is_nil(step), do: normalize_step(Atom.to_string(step))

  defp normalize_step(step) when is_binary(step) do
    case Map.fetch(@vm_start_steps, step) do
      {:ok, atom} -> {:ok, atom}
      :error -> :unknown_step
    end
  end

  defp normalize_step(_), do: :unknown_step

  # Anything that is not an explicit success is an error for this series —
  # a step that failed still consumed wall-clock and belongs in the timings.
  defp normalize_outcome(outcome) when outcome in [:ok, "ok"], do: :ok
  defp normalize_outcome(outcome) when outcome in [:skipped, "skipped"], do: :skipped
  defp normalize_outcome(_), do: :error

  # `Fusebox.TelemetryForwarder.serialize_value/1` stringifies every atom —
  # including `nil`, which arrives over HTTP as the literal string "nil". A
  # value that means "absent" must not be persisted as the four characters
  # n-i-l, or `WHERE reason IS NULL` stops meaning anything.
  defp denil(nil), do: nil
  defp denil("nil"), do: nil
  defp denil(""), do: nil
  defp denil(value) when is_binary(value), do: value
  defp denil(value), do: to_string(value)

  defp truncate(nil), do: nil
  defp truncate(value) when is_binary(value), do: String.slice(value, 0, 500)
  defp truncate(value), do: value |> inspect() |> String.slice(0, 500)

  # get_field/3 — retrieve a value from a map using atom or string key.
  # Events forwarded via HTTP arrive with string keys (JSON round-trip);
  # events emitted locally arrive with atom keys. We accept both.
  defp get_field(map, key, default) when is_atom(key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key)) || default
  end

  defp fusebox_scope(metadata) do
    get_field(metadata, :project_slug, nil) ||
      get_field(metadata, :server_name, :unknown)
  end

  defp rpc_scope(metadata) do
    {get_field(metadata, :function, :unknown), get_field(metadata, :project_slug, :_)}
  end

  defp build_step_scope(metadata) do
    get_field(metadata, :project_slug, :unknown)
  end

  # B-094: map a fusebox node (atom or JSON-stringified "fusebox@<mgmt_ip>") back
  # to its server name. nil if it doesn't match a configured server.
  defp server_for_fusebox_node(nil), do: nil

  defp server_for_fusebox_node(node) do
    node_str = to_string(node)

    Enum.find(FirecrackerManager.configured_servers(), fn server ->
      to_string(FirecrackerManager.fusebox_node(server)) == node_str
    end)
  end

  # Record the snapshot artifact (hash = identity), mark it present on the
  # publishing server + every verified peer, and carry size_bytes/cut_at.
  # Get-or-create so repeated publishes (the Publisher retries distribution
  # until every peer verifies) append presence rather than racing the
  # unique-hash identity; metadata backfills only nil fields (immutable file —
  # first record wins).
  defp record_snapshot(hash, servers, size_bytes, cut_at) do
    servers = servers |> Enum.filter(&is_binary/1) |> Enum.uniq()

    case IndexArtifact.for_hash(hash, authorize?: false, not_found_error?: false) do
      {:ok, nil} ->
        IndexArtifact.create(
          %{
            artifact_hash: hash,
            present_on_servers: servers,
            size_bytes: size_bytes,
            cut_at: cut_at
          },
          authorize?: false
        )

      {:ok, row} ->
        row =
          Enum.reduce(servers, row, fn server, acc ->
            case IndexArtifact.mark_present_on(acc, %{server_name: server}, authorize?: false) do
              {:ok, updated} -> updated
              _ -> acc
            end
          end)

        if (is_nil(row.size_bytes) and is_integer(size_bytes)) or
             (is_nil(row.cut_at) and not is_nil(cut_at)) do
          IndexArtifact.backfill_metadata(row, %{size_bytes: size_bytes, cut_at: cut_at}, authorize?: false)
        end

        :ok

      _ ->
        :ok
    end
  rescue
    e -> Logger.warning("TelemetryHandler: record_snapshot failed: #{Exception.message(e)}")
  end

  # cut_at travels as ISO8601 (it crosses the HTTP telemetry forwarder).
  defp parse_cut_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_cut_at(%DateTime{} = dt), do: dt
  defp parse_cut_at(_), do: nil

  defp broadcast(event_name, measurements, metadata) do
    check_clock_skew(metadata)

    Phoenix.PubSub.broadcast(
      OpsCenter.PubSub,
      "monitoring:telemetry",
      {:telemetry_event, event_name, measurements, metadata}
    )
  end

  # put_emitted_at/1 — sets :emitted_at if absent. Accepts both atom-key maps
  # (local BEAM emit) and string-key maps (HTTP round-trip).
  defp put_emitted_at(metadata) do
    cond do
      Map.has_key?(metadata, :emitted_at) -> metadata
      Map.has_key?(metadata, "emitted_at") -> metadata
      true -> Map.put(metadata, :emitted_at, DateTime.utc_now())
    end
  end

  defp check_clock_skew(%{emitted_at: %DateTime{} = emitted_at}) do
    do_skew_check(emitted_at)
  end

  defp check_clock_skew(%{"emitted_at" => iso}) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, emitted_at, _} -> do_skew_check(emitted_at)
      _ -> :ok
    end
  end

  defp check_clock_skew(_), do: :ok

  defp do_skew_check(emitted_at) do
    now = DateTime.utc_now()

    case DateTime.diff(now, emitted_at, :second) do
      delta when abs(delta) > @skew_warning_seconds ->
        Logger.warning(
          "TelemetryHandler: clock skew detected — " <>
            "emitted_at=#{DateTime.to_iso8601(emitted_at)} " <>
            "local_now=#{DateTime.to_iso8601(now)} " <>
            "delta=#{delta}s"
        )

      _ ->
        :ok
    end
  end
end

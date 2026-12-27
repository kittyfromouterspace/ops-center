defmodule OpsCenterWeb.DriftLive do
  @moduledoc """
  Read-only "drift" view: for every project with a `ProjectIntent`, show
  desired version vs observed version per replica server.

  This page is the canonical operator view in the new declarative model.
  See `docs/future-architecture.md`.

  Phase 0 / debug: data may be incomplete until the heartbeat path lands in
  Phase 1. `ReplicaState` rows that don't yet exist render as `:missing`.

  ## Operator escape hatch (B-010, manifest §5.1 #15)

  Admin-only per-row action dropdown that dispatches actuator primitives
  directly, bypassing the reconciler. Every dispatch writes an
  `OperatorAction` row before calling the actuator, then records the
  outcome. Idempotency guarantees from the actuator make this safe.
  """
  use OpsCenterWeb, :live_view

  import OpsCenterWeb.Live.AuthHelpers,
    only: [require_infrastructure_access: 1, require_admin: 1, admin?: 1]

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.ControlPlane.Converger.DivergenceRecorder
  alias OpsCenter.ControlPlane.PeerHealth
  alias OpsCenter.ControlPlane.Reconciler
  alias OpsCenter.ControlPlane.Reconciler.Actuator
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query

  @filters [{"drift", "Drift only"}, {"paused", "Paused"}, {"all", "All"}]

  # The actions the row menu offers, by the string the browser sends.
  @dispatch_actions %{
    "start_vm" => :start_vm,
    "stop_vm" => :stop_vm,
    "abandon_swap" => :abandon_swap,
    "apply_config" => :apply_config
  }

  @impl true
  def mount(_params, _session, socket) do
    case require_infrastructure_access(socket) do
      {:error, socket} ->
        {:ok, socket}

      :ok ->
        if connected?(socket) do
          Broadcaster.subscribe(:replicas)
          Broadcaster.subscribe(:peer_health)
        end

        rows = load_rows(socket.assigns.current_user)

        {:ok,
         socket
         |> assign(
           page_title: OpsCenterWeb.Nav.title(:drift),
           rows: rows,
           peers: OpsCenterWeb.PlatformHealthLive.peer_snapshot(),
           convergers: load_convergers(socket.assigns.current_user),
           dispatch_modal: nil,
           filters: @filters,
           filter: "drift"
         )
         |> assign_visible()}
    end
  end

  # B-5404: drift only (the default), paused missions, or every row.
  @impl true
  def handle_params(params, _uri, socket) do
    if Map.has_key?(socket.assigns, :rows) do
      filter =
        if params["filter"] in Enum.map(@filters, &elem(&1, 0)),
          do: params["filter"],
          else: "drift"

      {:noreply, socket |> assign(filter: filter) |> assign_visible()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    PeerHealth.probe_now()

    {:noreply,
     socket
     |> assign(
       rows: load_rows(socket.assigns.current_user),
       peers: OpsCenterWeb.PlatformHealthLive.peer_snapshot(),
       convergers: load_convergers(socket.assigns.current_user)
     )
     |> assign_visible()}
  end

  ## Operator dispatch events (admin-only)

  def handle_event("open_dispatch", params, socket) do
    case require_admin(socket) do
      {:error, socket} ->
        {:noreply, socket}

      :ok ->
        # B-5396: only the actions the row menu offers; anything else is
        # ignored rather than turned into an atom.
        case Map.fetch(@dispatch_actions, params["action"]) do
          {:ok, action} ->
            modal = %{
              action: action,
              project_slug: params["slug"],
              server_name: params["server"],
              target_version: params["target"] || "",
              reason: "",
              reason_error: nil
            }

            {:noreply, assign(socket, dispatch_modal: modal)}

          :error ->
            {:noreply, socket}
        end
    end
  end

  def handle_event("cancel_dispatch", _params, socket) do
    {:noreply, assign(socket, dispatch_modal: nil)}
  end

  # B-5396: the reason arrives with the form (it used to be read from a
  # stale assign, so it was always empty). Required: it is the audit trail.
  def handle_event("confirm_dispatch", params, socket) do
    case require_admin(socket) do
      {:error, socket} ->
        {:noreply, socket}

      :ok ->
        reason = String.trim(params["reason"] || "")

        case socket.assigns.dispatch_modal do
          nil ->
            {:noreply, socket}

          modal when reason == "" ->
            error = "Give a reason. It is written to the audit log."
            {:noreply, assign(socket, dispatch_modal: %{modal | reason: "", reason_error: error})}

          modal ->
            {:noreply, do_dispatch(socket, %{modal | reason: reason})}
        end
    end
  end

  ## PubSub

  @impl true
  def handle_info({:replicas, _payload}, socket) do
    {:noreply, socket |> assign(rows: load_rows(socket.assigns.current_user)) |> assign_visible()}
  end

  def handle_info({:peer_health, _payload}, socket) do
    {:noreply, assign(socket, peers: OpsCenterWeb.PlatformHealthLive.peer_snapshot())}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.page_header
      title={OpsCenterWeb.Nav.title(:drift)}
      subtitle="Desired versions compared with what is running."
    />

    <div class="mb-4 flex items-center gap-2">
      <button class="btn btn-sm btn-outline" phx-click="refresh">Refresh</button>
      <span :if={admin?(@current_user)} class="badge badge-outline badge-sm">
        Admin mode: dispatch enabled
      </span>
    </div>

    <%!-- B-1011: Converger divergences (§2.12/§1.6). A `:shadow` badge means the
          converger SAW this and deliberately did not act — which is the state a
          soak has to be reviewed in. --%>
    <div :if={@convergers != []} class="mb-4">
      <div class="mb-1 text-xs font-mono opacity-70">CONVERGER DIVERGENCE //</div>
      <div class="overflow-x-auto">
        <table class="table table-xs font-mono">
          <thead>
            <tr>
              <th>converger</th>
              <th>mode</th>
              <th>divergence</th>
              <th>first seen</th>
              <th>last converge</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={d <- @convergers}>
              <td class="font-bold">{d.converger}</td>
              <td>
                <span class={"badge badge-xs " <> converger_mode_class(d.mode)}>{d.mode}</span>
              </td>
              <td class="max-w-md truncate" title={d.summary}>{d.summary}</td>
              <td class="opacity-70">{format_age(d.first_seen_at)}</td>
              <td>
                <span
                  :if={d.converge_outcome}
                  class={"badge badge-xs " <> converge_outcome_class(d.converge_outcome)}
                >
                  {d.converge_outcome}
                </span>
                <span :if={is_nil(d.converge_outcome)} class="opacity-50">
                  {if d.mode == :shadow, do: "not acted (shadow)", else: "—"}
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>

    <div :if={any_peer_unreachable?(@peers)} class="alert alert-error mb-4 text-xs">
      <div>
        <div class="font-bold">CLUSTER OVERLAY DEGRADED</div>
        <div>
          One or more Fusebox peers are unreachable. Reconciler decisions will surface as
          <code>:node_unreachable</code>
          / <code>:artifact_not_present</code>
          until the mgmt VXLAN is restored. Run
          <code>ansible-playbook playbooks/setup-cluster-networks.yml</code>
          if a host was rebooted; see <code>infrastructure/runbooks/cluster-networking.md</code>
          for details.
        </div>
      </div>
    </div>

    <div class="mb-3 flex items-center gap-3 text-sm" id="drift-filters">
      <span class="text-base-content/60">Show:</span>
      <.link
        :for={{id, label} <- @filters}
        patch={~p"/drift?#{[filter: id]}"}
        class={["link", @filter == id && "link-primary font-bold"]}
      >
        {label}
      </.link>
      <span class="flex-1"></span>
      <.link navigate={~p"/platform"} class="link text-xs">Platform health</.link>
    </div>

    <div :if={@visible_rows != []} class="overflow-x-auto">
      <table id="drift-table" class="table table-sm">
        <thead>
          <tr>
            <th>Mission</th>
            <th>Server</th>
            <th>Desired</th>
            <th>Running</th>
            <th>Health</th>
            <th>Swap</th>
            <th>Last seen</th>
            <th :if={admin?(@current_user)}>Actions</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @visible_rows} class={row_class(row)}>
            <td class="font-mono align-top">
              <details>
                <summary class="cursor-pointer">
                  {row.project_slug}
                  <span :if={row.paused} class="badge badge-ghost badge-xs ml-1">paused</span>
                </summary>
                <dl class="mt-2 grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-xs font-sans">
                  <dt class="opacity-60">Build</dt>
                  <dd>
                    <span class={"badge badge-xs " <> artifact_class(row.artifact_status)}>
                      {row.artifact_status || "none"}
                    </span>
                  </dd>
                  <dt class="opacity-60">Resources</dt>
                  <dd>
                    <span
                      :if={row.resource_health && elem(row.resource_health, 0) != :unknown}
                      class={"badge badge-xs " <> pressure_class(elem(row.resource_health, 0))}
                      title={rh_title(row, elem(row.resource_health, 1))}
                    >
                      {rh_label(row.resource_health)}
                    </span>
                    <span :if={!row.resource_health || elem(row.resource_health, 0) == :unknown}>
                      no data
                    </span>
                  </dd>
                  <dt class="opacity-60">Reconciler</dt>
                  <dd>
                    <span class={"badge badge-xs " <> decision_class(row.decision)}>
                      {row.decision || "none"}
                    </span>
                    <span :if={row.decision_reason} class="block opacity-70">{row.decision_reason}</span>
                  </dd>
                  <dt class="opacity-60">Placement</dt>
                  <dd>{row[:placement_name] || "default"}</dd>
                  <dt class="opacity-60">State</dt>
                  <dd>{drift_label(row)}</dd>
                </dl>
              </details>
            </td>
            <td class="align-top">{row.server_name}</td>
            <td class="font-mono align-top">{short(row.desired_version)}</td>
            <td class="font-mono align-top">{short(row.observed_version)}</td>
            <td class="align-top">
              <span class={"badge " <> health_class(row.health)}>{health_label(row.health)}</span>
              <span
                :if={row.github_drift?}
                class="badge badge-warning badge-sm ml-1"
                title={"GitHub head: #{row.github_sha && short(row.github_sha)}"}
              >
                GitHub ahead
              </span>
              <span
                :if={row.github_error && !row.github_drift?}
                class="badge badge-ghost badge-sm ml-1"
              >
                GitHub unknown
              </span>
              <span
                :if={row.migrations_pending && row.migrations_pending > 0}
                class="badge badge-error badge-sm ml-1"
                title="Compiled-in database migrations not applied: the code is ahead of the schema. See the schema-migrations-lagging runbook."
              >
                {row.migrations_pending} migrations pending
              </span>
            </td>
            <td class="align-top">
              <span class={"badge " <> swap_phase_class(row.swap_phase)} title={swap_phase_title(row)}>
                {row.swap_phase || "idle"}
              </span>
              <span :if={row.last_swap_error} class="text-error text-xs block font-mono">
                {String.slice(row.last_swap_error, 0, 60)}
              </span>
              <span
                :if={apply_config_in_flight?(row)}
                class="badge badge-warning badge-outline badge-xs mt-1"
                title={"target config #{short(row.desired_config_hash)}"}
              >
                config apply
              </span>
            </td>
            <td class="align-top"><.time at={row.last_heartbeat_at} format={:relative} /></td>
            <td :if={admin?(@current_user)} class="align-top">
              <div class="dropdown dropdown-end">
                <label tabindex="0" class="btn btn-xs btn-ghost">▾</label>
                <ul
                  tabindex="0"
                  class="dropdown-content z-[1] menu p-1 shadow bg-base-100 rounded-box w-48 text-xs"
                >
                  <li>
                    <button
                      phx-click="open_dispatch"
                      phx-value-action="start_vm"
                      phx-value-slug={row.project_slug}
                      phx-value-server={row.server_name}
                      phx-value-target={row.desired_version}
                    >
                      Start VM (desired)
                    </button>
                  </li>
                  <li>
                    <button
                      phx-click="open_dispatch"
                      phx-value-action="stop_vm"
                      phx-value-slug={row.project_slug}
                      phx-value-server={row.server_name}
                      phx-value-target={row.swap_target_version || row.observed_version}
                    >
                      Stop VM
                    </button>
                  </li>
                  <li :if={row.swap_phase not in [:idle, nil]}>
                    <button
                      phx-click="open_dispatch"
                      phx-value-action="abandon_swap"
                      phx-value-slug={row.project_slug}
                      phx-value-server={row.server_name}
                      phx-value-target={row.swap_target_version}
                    >
                      Abandon swap
                    </button>
                  </li>
                  <li>
                    <button
                      phx-click="open_dispatch"
                      phx-value-action="apply_config"
                      phx-value-slug={row.project_slug}
                      phx-value-server={row.server_name}
                      phx-value-target=""
                    >
                      Apply config
                    </button>
                  </li>
                </ul>
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>

    <.empty_state
      :if={@rows == []}
      message="No mission has a desired version yet. Deploy a mission to see it here."
      icon_name="hero-arrow-path"
    />
    <.empty_state
      :if={@rows != [] and @visible_rows == []}
      message={empty_filter_message(@filter)}
      icon_name="hero-check-circle"
    />

    <%!-- Operator dispatch confirmation (B-010). B-5396: a form, so the
         reason is submitted with it. --%>
    <div :if={@dispatch_modal != nil} id="dispatch-dialog" class="modal modal-open">
      <.form
        for={%{}}
        id="dispatch-form"
        phx-submit="confirm_dispatch"
        class="modal-box max-w-md"
      >
        <h3 class="font-bold text-sm mb-1">Dispatch an action</h3>
        <p class="text-xs opacity-70 mb-4">
          This acts on the server directly, not through the reconciler. It is written to the audit log before it runs.
        </p>

        <dl class="bg-base-200 rounded p-3 text-xs font-mono mb-4 space-y-1">
          <div>
            <dt class="inline opacity-60">Action:</dt>
            <dd class="inline">{dispatch_action_label(@dispatch_modal.action)}</dd>
          </div>
          <div>
            <dt class="inline opacity-60">Mission:</dt>
            <dd class="inline">{@dispatch_modal.project_slug}</dd>
          </div>
          <div>
            <dt class="inline opacity-60">Server:</dt>
            <dd class="inline">{@dispatch_modal.server_name}</dd>
          </div>
          <div :if={@dispatch_modal.target_version not in [nil, ""]}>
            <dt class="inline opacity-60">Version:</dt>
            <dd class="inline">{short(@dispatch_modal.target_version)}</dd>
          </div>
        </dl>

        <div class="form-control mb-4">
          <label class="label" for="dispatch-reason">
            <span class="label-text text-xs">Reason</span>
          </label>
          <input
            type="text"
            id="dispatch-reason"
            name="reason"
            value={@dispatch_modal.reason}
            class={[
              "input input-bordered input-sm font-mono",
              @dispatch_modal.reason_error && "input-error"
            ]}
            placeholder="For example: reconciler stuck, manual recovery"
            autocomplete="off"
            required
            phx-mounted={JS.focus()}
          />
          <p
            :if={@dispatch_modal.reason_error}
            id="dispatch-reason-error"
            role="alert"
            class="text-xs text-error mt-1"
          >
            {@dispatch_modal.reason_error}
          </p>
        </div>

        <div class="modal-action">
          <button
            type="button"
            id="dispatch-cancel"
            class="btn btn-sm btn-ghost"
            phx-click="cancel_dispatch"
          >
            Cancel
          </button>
          <button type="submit" class="btn btn-sm btn-error" phx-disable-with="Dispatching...">
            Dispatch
          </button>
        </div>
      </.form>
      <div class="modal-backdrop" phx-click="cancel_dispatch"></div>
    </div>
    """
  end

  ## Dispatch implementation

  defp dispatch_action_label(:start_vm), do: "Start VM"
  defp dispatch_action_label(:stop_vm), do: "Stop VM"
  defp dispatch_action_label(:abandon_swap), do: "Abandon swap"
  defp dispatch_action_label(:apply_config), do: "Apply config"

  defp do_dispatch(socket, %{
         action: action,
         project_slug: slug,
         server_name: server_name,
         target_version: target_version,
         reason: reason
       }) do
    user = socket.assigns.current_user

    with {:ok, project} <- load_project_by_slug(slug),
         {:ok, server} <- load_server_by_name(server_name),
         {:ok, intent} <- load_intent_for_project(project.id),
         {:ok, audit} <- record_audit(action, project, server, target_version, reason, user) do
      result = execute_dispatch(action, project, server, intent, target_version)
      record_audit_outcome(audit, result)
      Broadcaster.broadcast(:replicas, %{event: :operator_action, project_id: project.id})

      case result do
        :ok ->
          socket
          |> put_flash(
            :info,
            "#{dispatch_action_label(action)} dispatched for #{slug} on #{server_name}."
          )
          |> assign(dispatch_modal: nil, rows: load_rows(user))

        {:error, reason} ->
          socket
          |> put_flash(
            :error,
            "#{dispatch_action_label(action)} failed for #{slug} on #{server_name}: #{inspect(reason)}"
          )
          |> assign(dispatch_modal: nil, rows: load_rows(user))
      end
    else
      {:error, reason} ->
        put_flash(socket, :error, "Dispatch setup failed: #{inspect(reason)}")
    end
  end

  defp execute_dispatch(:start_vm, project, server, intent, _target) do
    artifact = load_artifact(project.id, intent && intent.desired_version)

    ctx =
      build_ctx(
        :swap_start_new,
        project,
        server,
        intent,
        artifact,
        intent && intent.desired_version
      )

    actuator().swap_start_new(ctx)
  end

  defp execute_dispatch(:stop_vm, project, server, intent, target_version) do
    effective_target = non_empty(target_version) || (intent && intent.desired_version)
    ctx = build_ctx(:swap_reap, project, server, intent, nil, effective_target)
    actuator().swap_reap(ctx, effective_target)
  end

  defp execute_dispatch(:abandon_swap, project, server, _intent, _target) do
    # B-410: the open-attempt key gained a placement dimension; /drift's manual
    # abandon targets the "default" placement (per-placement drift rows land with
    # the Slice 4 /drift re-key).
    # authz: fleet-operator only page; dispatch events are require_admin-gated and audited
    case SwapAttempt.open_for_replica(project.id, server.id, "default", authorize?: false) do
      {:ok, attempt} when not is_nil(attempt) ->
        case SwapAttempt.end_attempt(attempt, :abandoned, authorize?: false) do
          {:ok, _} -> :ok
          {:error, _} = err -> err
        end

      {:ok, nil} ->
        {:error, :no_open_swap_attempt}

      {:error, _} = err ->
        err
    end
  end

  defp execute_dispatch(:apply_config, project, server, intent, _target) do
    ctx = build_ctx(:apply_config, project, server, intent, nil, nil)
    actuator().apply_config(ctx)
  end

  defp build_ctx(action, project, server, intent, artifact, target_version) do
    %{
      project: project,
      server: server,
      intent: intent,
      artifact: artifact,
      decision: %Reconciler.Decision{
        decision: action,
        desired_version: intent && intent.desired_version,
        desired_config_hash: intent && intent.desired_config_hash,
        swap_target_version: target_version
      }
    }
  end

  defp actuator, do: Actuator.configured()

  ## Resource loaders for dispatch

  defp load_project_by_slug(slug) do
    query = Ash.Query.filter(Project, slug == ^slug)

    # authz: fleet-operator only page; dispatch events are require_admin-gated and audited
    case SafeRead.read_one(query, authorize?: false) do
      {:ok, nil} -> {:error, :project_not_found}
      result -> result
    end
  end

  defp load_server_by_name(name) do
    query = Ash.Query.filter(Server, name == ^name)

    # authz: fleet-operator only page; dispatch events are require_admin-gated and audited
    case SafeRead.read_one(query, authorize?: false) do
      {:ok, nil} -> {:error, :server_not_found}
      result -> result
    end
  end

  defp load_intent_for_project(project_id) do
    query = Ash.Query.filter(ProjectIntent, project_id == ^project_id)
    # authz: fleet-operator only page; dispatch events are require_admin-gated and audited
    SafeRead.read_one(query, authorize?: false)
  end

  defp load_artifact(_project_id, nil), do: nil

  defp load_artifact(project_id, hash) do
    query = Ash.Query.filter(BuildArtifact, project_id == ^project_id and artifact_hash == ^hash)

    # authz: fleet-operator only page; dispatch events are require_admin-gated and audited
    case SafeRead.read_one(query, authorize?: false) do
      {:ok, artifact} -> artifact
      _ -> nil
    end
  end

  defp record_audit(action, project, server, target_version, reason, user) do
    attrs = %{
      action_type: action,
      project_id: project.id,
      server_id: server.id,
      target_version: non_empty(target_version),
      reason: reason,
      actor_id: user.id,
      actor_email: to_string(user.email)
    }

    OperatorAction
    # authz: fleet-operator only page; dispatch events are require_admin-gated and audited
    |> Ash.Changeset.for_create(:record, attrs, authorize?: false)
    |> Ash.create(authorize?: false)
  end

  defp record_audit_outcome(audit, :ok) do
    audit
    # authz: fleet-operator only page; dispatch events are require_admin-gated and audited
    |> Ash.Changeset.for_update(:update_outcome, %{outcome: :ok}, authorize?: false)
    |> Ash.update(authorize?: false)
  end

  defp record_audit_outcome(audit, {:error, reason}) do
    audit
    |> Ash.Changeset.for_update(
      :update_outcome,
      %{outcome: :error, outcome_reason: inspect(reason)},
      # authz: fleet-operator only page; dispatch events are require_admin-gated and audited
      authorize?: false
    )
    |> Ash.update(authorize?: false)
  end

  defp non_empty(nil), do: nil
  defp non_empty(""), do: nil
  defp non_empty(s) when is_binary(s), do: s

  ## Row loading — the derivation now lives in `OpsCenter.Drift`, the canonical
  ## source shared with the mobile read API (`GET /api/v1/drift`, B-158).
  ## Manifest §1.6: `/drift` and the API must agree, so there is exactly one
  ## derivation. The LiveView keeps its own `:current_user` actor scoping.

  defp load_rows(actor), do: OpsCenter.Drift.rows(actor)

  defp assign_visible(socket) do
    rows = socket.assigns.rows

    visible =
      case socket.assigns.filter do
        "paused" -> Enum.filter(rows, & &1.paused)
        "all" -> rows
        _ -> Enum.filter(rows, &(not &1.paused and drift?(&1)))
      end

    assign(socket, visible_rows: visible)
  end

  defp empty_filter_message("paused"), do: "No mission is paused."

  defp empty_filter_message(_), do: "Everything runs the version it should. Show all to see every row."

  defp row_class(%{paused: true}), do: "opacity-60"

  defp row_class(row) do
    if drift?(row), do: "bg-error/10", else: ""
  end

  defp drift?(row) do
    cond do
      # `:n_a` means "this row's project doesn't go through the
      # reconciler" (paused intent, self-managed deploy strategy).
      # Not drift; never counts as red.
      row.health == :n_a -> false
      row.health in [:missing, :down, :unknown] -> true
      # Both desired and observed nil = "no version tracking" (e.g.
      # build_agent, whose image isn't content-addressed). Not drift —
      # the row's heartbeat health is the only signal that matters.
      is_nil(row.desired_version) and is_nil(row.observed_version) -> false
      is_nil(row.observed_version) -> true
      row.observed_version != row.desired_version -> true
      true -> false
    end
  end

  defp drift_label(row) do
    cond do
      row.paused -> "paused"
      drift?(row) -> "drift"
      true -> "ok"
    end
  end

  defp health_class(:ok), do: "badge-success"
  defp health_class(:degraded), do: "badge-warning"
  defp health_class(:down), do: "badge-error"
  defp health_class(:missing), do: "badge-error"
  # `:n_a` is the "out of reconciler scope" sentinel (paused intents,
  # self-managed projects like build_agent). Stays neutral so the row
  # doesn't visually compete with real-drift rows.
  defp health_class(:n_a), do: "badge-ghost"
  defp health_class(_), do: "badge-ghost"

  defp health_label(:n_a), do: "n/a"
  defp health_label(other), do: to_string(other)

  # B-052: resource pressure colour thresholds.
  # < 75% → green (success), 75–89% → yellow (warning), ≥ 90% → red (error)
  # B-117 Phase 2.5: the single cgroup-PSI pressure tile.
  defp pressure_class(:ok), do: "badge-success"
  defp pressure_class(:warn), do: "badge-warning"
  defp pressure_class(:crit), do: "badge-error"
  defp pressure_class(_), do: "badge-ghost"

  # Combined tile label: the single worst contributor as "<icon> N%". Disk/mem
  # are utilization (75/90% thresholds, 💾/🧠); cpu/mem/io are PSI stall %
  # (5/20%, ⚡). Worst by severity, then value.
  defp rh_label({_level, b}) do
    [
      {util_sev(b[:disk]), b[:disk], "💾"},
      {util_sev(b[:mem]), b[:mem], "🧠"},
      {psi_sev(b[:psi_cpu]), b[:psi_cpu], "CPU⚡"},
      {psi_sev(b[:psi_mem]), b[:psi_mem], "MEM⚡"},
      {psi_sev(b[:psi_io]), b[:psi_io], "IO⚡"}
    ]
    |> Enum.reject(fn {_sev, v, _} -> is_nil(v) end)
    |> case do
      [] ->
        "—"

      cs ->
        cs
        |> Enum.max_by(fn {sev, v, _} -> {sev, v} end)
        |> then(fn {_, v, icon} -> "#{icon} #{round(v)}%" end)
    end
  end

  defp rh_label(_), do: "—"

  # Hover breakdown: disk/mem utilization (+ MB) and per-resource PSI stall + OOM.
  defp rh_title(row, b) do
    "Disk #{util_detail(b[:disk], row.disk_used_mb, row.disk_total_mb)} · " <>
      "Mem #{util_detail(b[:mem], row.mem_used_mb, row.mem_total_mb)} (guest) · " <>
      "stall CPU #{pct1(b[:psi_cpu])} Mem #{pct1(b[:psi_mem])} IO #{pct1(b[:psi_io])} · " <>
      "OOM-kills #{b[:oom_kill] || 0}"
  end

  defp util_detail(nil, _u, _t), do: "—"
  defp util_detail(pct, u, t), do: "#{round(pct)}% (#{u}/#{t} MB)"

  defp util_sev(nil), do: nil
  defp util_sev(p) when p >= 90, do: 2
  defp util_sev(p) when p >= 75, do: 1
  defp util_sev(_), do: 0

  defp psi_sev(nil), do: nil
  defp psi_sev(p) when p >= 20, do: 2
  defp psi_sev(p) when p >= 5, do: 1
  defp psi_sev(_), do: 0

  defp pct1(nil), do: "—"
  defp pct1(v) when is_number(v), do: :erlang.float_to_binary(v * 1.0, decimals: 1) <> "%"

  defp swap_phase_class(:idle), do: "badge-ghost"
  defp swap_phase_class(:swap_start_new), do: "badge-info"
  defp swap_phase_class(:swap_health_check_new), do: "badge-info"
  defp swap_phase_class(:swap_wait_haproxy), do: "badge-warning"
  defp swap_phase_class(:swap_drain), do: "badge-warning"
  defp swap_phase_class(:swap_reap_old), do: "badge-info"
  defp swap_phase_class(:swap_rollback), do: "badge-error"
  defp swap_phase_class(_), do: "badge-ghost"

  defp apply_config_in_flight?(%{
         decision: :bare_metal_in_flight,
         desired_config_hash: desired,
         observed_config_hash: observed,
         last_apply_attempted_at: %DateTime{}
       })
       when is_binary(desired) and is_binary(observed) and desired != observed, do: true

  defp apply_config_in_flight?(_), do: false

  defp swap_phase_title(row) do
    target = row.swap_target_version && short(row.swap_target_version)

    case row.swap_phase do
      :idle -> "no swap in flight"
      _ -> "target=#{target || "—"} phase_at=#{format_time(row.last_swap_phase_at)}"
    end
  end

  defp artifact_class(:ready), do: "badge-success"
  defp artifact_class(:building), do: "badge-info"
  defp artifact_class(:pending), do: "badge-info"
  defp artifact_class(:failed), do: "badge-error"
  defp artifact_class(:gc_eligible), do: "badge-ghost"
  defp artifact_class(_), do: "badge-ghost"

  defp decision_class(:converged), do: "badge-success"
  defp decision_class(:apply_version), do: "badge-warning"
  defp decision_class(:apply_config), do: "badge-warning"
  defp decision_class(:bare_metal_in_flight), do: "badge-warning badge-outline"
  defp decision_class(:await_artifact), do: "badge-info"
  defp decision_class(:await_heartbeat), do: "badge-info"
  defp decision_class(:paused), do: "badge-ghost"
  defp decision_class(:no_intent), do: "badge-ghost"
  defp decision_class(_), do: "badge-ghost"

  # B-1011: what every Converger currently sees as diverged. Until now the
  # Runner's divergence telemetry had NO consumer, so five convergers sat in
  # :shadow with nothing an operator could read — and §1.6 requires the signal be
  # visible BEFORE anything acts on it.
  defp load_convergers(actor), do: DivergenceRecorder.current(actor)

  defp any_peer_unreachable?(peers) do
    Enum.any?(peers, fn {_, s} -> s.status == :unreachable or s.status == :error end)
  end

  defp short(nil), do: "—"
  defp short(s) when is_binary(s), do: String.slice(s, 0, 12)

  defp format_time(nil), do: "—"

  defp format_time(%DateTime{} = dt) do
    seconds_ago = DateTime.diff(DateTime.utc_now(), dt)

    cond do
      seconds_ago < 60 -> "#{seconds_ago}s ago"
      seconds_ago < 3600 -> "#{div(seconds_ago, 60)}m ago"
      seconds_ago < 86_400 -> "#{div(seconds_ago, 3600)}h ago"
      true -> "#{div(seconds_ago, 86_400)}d ago"
    end
  end

  defp converger_mode_class(:authoritative), do: "badge-warning"
  defp converger_mode_class(:shadow), do: "badge-ghost"
  defp converger_mode_class(_), do: "badge-outline"

  defp converge_outcome_class(:ok), do: "badge-success"
  defp converge_outcome_class(:rate_limited), do: "badge-ghost"
  defp converge_outcome_class(_), do: "badge-error"

  # How long this divergence has been open. A converger that has been "about to
  # act" for days is the thing a soak review needs to notice.
  defp format_age(nil), do: "—"

  defp format_age(%DateTime{} = at) do
    case DateTime.diff(DateTime.utc_now(), at, :second) do
      s when s < 60 -> "#{s}s"
      s when s < 3600 -> "#{div(s, 60)}m"
      s when s < 86_400 -> "#{div(s, 3600)}h"
      s -> "#{div(s, 86_400)}d"
    end
  end

  defp format_age(_), do: "—"
end

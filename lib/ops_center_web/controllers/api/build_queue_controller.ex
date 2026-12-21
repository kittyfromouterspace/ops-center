defmodule OpsCenterWeb.Api.BuildQueueController do
  @moduledoc """
  Internal API for the build agent's pull-based queue worker.

  See `docs/future-architecture.md` §4.4.

  Endpoints (all under `/api/internal/build-queue`, behind
  `INTERNAL_API_TOKEN`):

    * `POST /claim` — atomically claim the oldest `:queued` row across
      all projects. Returns the row plus the full project payload the
      build needs, or `204 No Content` if nothing is queued.
    * `POST /:id/done` — mark a row `:done` with the produced artifact
      hash.
    * `POST /:id/failed` — mark a row `:failed` with an error message.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.ControlPlane.BuildClaim
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.Project
  alias OpsCenter.Infrastructure.FirecrackerManager

  require Logger

  plug OpsCenterWeb.Plugs.RequireBuildWorker

  # Claim is handled by `OpsCenter.ControlPlane.BuildClaim` so it can be
  # both atomic across competing pollers (FOR UPDATE SKIP LOCKED) and
  # serialized per-project (no claim if another row for the same project
  # is currently :building). With multiple build VMs polling the same
  # endpoint, the legacy "read then update" path would race. See
  # `OpsCenter.ControlPlane.BuildClaim` and docs/future-architecture.md
  # §4.4.
  def claim(conn, params) do
    worker_node = Map.get(params, "worker_node") || to_string(node())

    case BuildClaim.claim_next(worker_node) do
      {:ok, :none} ->
        send_resp(conn, 204, "")

      {:ok, row} ->
        json(conn, build_payload(row))

      {:error, reason} ->
        Logger.warning("BuildClaim.claim_next failed: #{inspect(reason)}")
        conn |> put_status(:internal_server_error) |> json(%{error: "internal"})
    end
  end

  def done(conn, %{"id" => id} = params) do
    with {:ok, hash} <- fetch_string(params, "artifact_hash"),
         {:ok, row} <- get_row(id) do
      row
      # authz: internal API, caller is the build worker (RequireBuildWorker)
      |> Ash.Changeset.for_update(:mark_done, %{artifact_hash: hash}, authorize?: false)
      |> Ash.update()
      |> respond(conn)
    else
      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "not_found"})

      {:error, msg} when is_binary(msg) ->
        conn |> put_status(:bad_request) |> json(%{error: msg})
    end
  end

  def failed(conn, %{"id" => id} = params) do
    with {:ok, msg} <- fetch_string(params, "error_message"),
         {:ok, row} <- get_row(id) do
      row
      # authz: internal API, caller is the build worker (RequireBuildWorker)
      |> Ash.Changeset.for_update(:mark_failed, %{error_message: msg}, authorize?: false)
      |> Ash.update()
      |> respond(conn)
    else
      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "not_found"})

      {:error, msg} when is_binary(msg) ->
        conn |> put_status(:bad_request) |> json(%{error: msg})
    end
  end

  # B-067: record a build step
  def step(conn, %{"id" => id} = params) do
    case get_row(id) do
      {:ok, row} ->
        current_step = params["current_step"] || row.current_step
        step_started_at = params["step_started_at"] || DateTime.utc_now()
        steps_completed = params["steps_completed"] || row.steps_completed || []

        row
        |> Ash.Changeset.for_update(
          :record_step,
          %{
            current_step: current_step,
            step_started_at: step_started_at,
            steps_completed: steps_completed
          },
          # authz: internal API, caller is the build worker (RequireBuildWorker)
          authorize?: false
        )
        |> Ash.update()
        |> respond(conn)

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "not_found"})
    end
  end

  # B-067: append log lines
  def log(conn, %{"id" => id} = params) do
    case get_row(id) do
      {:ok, row} ->
        lines = params["lines"] || []
        existing = row.log_tail || []
        tail = Enum.take(existing ++ List.wrap(lines), -500)

        row
        # authz: internal API, caller is the build worker (RequireBuildWorker)
        |> Ash.Changeset.for_update(:append_log, %{log_tail: tail}, authorize?: false)
        |> Ash.update()
        |> respond(conn)

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "not_found"})
    end
  end

  defp build_payload(claimed) do
    # authz: internal API, caller is the build worker (RequireBuildWorker)
    {:ok, project} = Ash.get(Project, claimed.project_id, authorize?: false)

    # Maps Project.deploy_strategy to the deploy_mode Fusebox.DeployOrchestrator
    # dispatches on. :bare_metal is the host-service self-deploy path
    # (fusebox itself); :hot_upgrade does in-place; everything else is the
    # cold blue-green VM path. Without this the QueuePoller defaulted every
    # build to :cold and a fusebox push tried to start a VM, never produced
    # a tarball.
    # B-4732: framework profile + operator config, so the builder picks
    # the right pipeline (composer/npm/uv/static) without re-deriving
    # anything from the repo contents.
    put_release_verification(
      %{
        build_queue_id: claimed.id,
        project_slug: project.slug,
        project_id: project.id,
        source_ref: claimed.source_ref,
        source_branch: claimed.source_branch || project.branch || "main",
        repo: project.repo,
        repo_url: OpsCenter.Helpers.normalize_repo_url(project.repo, project.slug),
        target_servers: project.target_servers || [],
        targets: build_targets(project),
        release_name: project.release_name,
        release_module: project.release_module,
        release_cookie: project.release_cookie,
        project_type: project.project_type,
        port: project.port,
        domain: project.domain,
        domains: project.domains || [],
        memory_mb: project.memory_mb,
        disk_size_mb: project.disk_size_mb,
        cpu_units: project.cpu_units,
        health_path: project.health_path,
        network_id: project.network_id,
        vm_ip: project.vm_ip,
        backend_release_name: project.backend_release_name,
        workspace_image_variant: project.workspace_image_variant,
        stack: to_string(project.stack || :phoenix),
        config: project.config || %{},
        deploy_mode: deploy_mode_for(project)
      },
      claimed
    )
  end

  # B-4874: a release build carries its tag and this installation's allowed
  # signers; the builder refuses to build unless the tag verifies. A row
  # without `verify_tag` gets neither key, so older builders see no change.
  defp put_release_verification(payload, %{verify_tag: tag}) when is_binary(tag) and tag != "" do
    channel = OpsCenter.Domain.ReleaseChannel.get()

    payload
    |> Map.put(:verify_tag, tag)
    |> Map.put(:allowed_signers, channel.allowed_signers || "")
  end

  defp put_release_verification(payload, _claimed), do: payload

  # Hot upgrade is a BEAM-only mechanism (beam tarballs into a running
  # release); non-Elixir stacks always cold-swap (B-4732).
  defp deploy_mode_for(project) do
    case project.deploy_strategy do
      :bare_metal -> "bare_metal"
      :hot_upgrade when project.stack in [:phoenix, :otp] -> "hot"
      _ -> "cold"
    end
  end

  # Convert ["server1", "server2"] into the target maps the build_agent /
  # Fusebox.DeployOrchestrator expect: %{server_name, fusebox_node,
  # wireguard_ip}. Found 2026-04-26 during rollout — without this, the
  # build_agent receives an empty `targets` list and DeployOrchestrator
  # logs "Starting parallel cold deploy to 0 server(s)" then exits :ok.
  defp build_targets(project) do
    # authz: internal API, caller is the build worker (RequireBuildWorker)
    {:ok, all_servers} = Ash.read(OpsCenter.Domain.Server, authorize?: false)
    by_name = Map.new(all_servers, &{&1.name, &1})

    project.target_servers
    |> List.wrap()
    |> Enum.map(fn name ->
      case Map.get(by_name, name) do
        nil ->
          nil

        server ->
          %{
            server_name: server.name,
            fusebox_node: fusebox_node_for(server),
            wireguard_ip: server.wireguard_ip
          }
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  # Resolve via FirecrackerManager (explicit config wins, else index-derived
  # via OpsCenter.Topology) so a newly-registered serverN gets a real node
  # instead of `fusebox@unknown-…` (B-171).
  defp fusebox_node_for(%{name: name}) do
    # Fallback stays a plain string: this value only reaches the builder
    # claim JSON (Jason renders the resolved node atom identically), and
    # interpolating a DB-sourced name into an atom literal is exactly the
    # BinToAtom shape Sobelow flags — no new atom per server name.
    FirecrackerManager.fusebox_node(name) || "fusebox@unknown-#{name}"
  end

  defp get_row(id) do
    # authz: internal API, caller is the build worker (RequireBuildWorker)
    case Ash.get(BuildQueue, id, authorize?: false) do
      {:ok, row} -> {:ok, row}
      {:error, _} -> {:error, :not_found}
    end
  end

  defp respond({:ok, _row}, conn), do: json(conn, %{status: "ok"})

  defp respond({:error, reason}, conn) do
    Logger.warning("BuildQueue update failed: #{inspect(reason)}")
    conn |> put_status(:unprocessable_entity) |> json(%{error: "update_failed"})
  end

  defp fetch_string(params, key) do
    case Map.get(params, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, "missing_or_blank:#{key}"}
    end
  end
end

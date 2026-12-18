defmodule OpsCenterWeb.Api.InternalController do
  @moduledoc """
  Internal API endpoints for the Build Agent to report deployment
  status and logs back to OpsCenter.

  These endpoints are authenticated via a shared `INTERNAL_API_TOKEN`.
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.Agent.DiscordNotifier
  alias OpsCenter.ControlPlane.SshCertSigner
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.PublicEndpointStatus
  alias OpsCenter.Domain.Server
  alias OpsCenter.Domain.ServerNetworkPool
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query
  require Logger

  @valid_statuses ~w(building deploying completed failed)

  def append_log(conn, %{"id" => id, "lines" => lines}) when is_binary(lines) do
    with {:ok, deployment} <- fetch_deployment(id),
         {:ok, updated} <- append_log_lines(deployment, lines) do
      # Broadcast to both the general topic and the deployment-specific topic
      Broadcaster.broadcast(:deployments, id, %{
        event: :log_output,
        data: lines
      })

      json(conn, %{status: "ok", log_length: String.length(updated.log || "")})
    else
      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "Deployment not found"})

      {:error, reason} ->
        Logger.error("Failed to append log to deployment #{id}: #{inspect(reason)}")
        conn |> put_status(:unprocessable_entity) |> json(%{error: "Failed to append log"})
    end
  end

  def append_log(conn, %{"id" => _id}) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Missing or invalid 'lines' parameter (must be a string)"})
  end

  def update_status(conn, %{"id" => id, "status" => status_str} = params) do
    with true <- status_str in @valid_statuses,
         status_atom = String.to_existing_atom(status_str),
         {:ok, deployment} <- fetch_deployment(id),
         attrs = build_status_attrs(status_atom, params),
         {:ok, updated} <- do_update(deployment, attrs) do
      # Broadcast status change so DeploymentLive reloads the record
      Broadcaster.broadcast(:deployments, id, %{
        event: :status_changed,
        status: status_atom
      })

      # When the Build Agent reports :completed, verify all target servers
      # have actually converged. The Build Agent fires the callback after
      # server1 completes — server2 may still be booting. If convergence
      # is incomplete, log a warning so we can detect this reliability gap.
      if status_atom == :completed do
        check_server_convergence(updated)
      end

      # Send Discord notification for build start and terminal statuses
      if status_atom in [:building, :completed, :failed] do
        notify_discord(updated, status_atom)
      end

      json(conn, %{status: "ok", deployment_status: status_str})
    else
      false ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "Invalid status. Must be one of: #{Enum.join(@valid_statuses, ", ")}"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "Deployment not found"})

      {:error, reason} ->
        Logger.error("Failed to update status for deployment #{id}: #{inspect(reason)}")
        conn |> put_status(:unprocessable_entity) |> json(%{error: "Failed to update status"})
    end
  end

  def update_status(conn, %{"id" => _id}) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Missing 'status' parameter"})
  end

  def push_telemetry(conn, %{"id" => id, "phase" => phase, "event" => event} = params) do
    metadata = Map.get(params, "metadata", %{})

    step =
      case event do
        "phase_transition" ->
          from = metadata["from"] || "unknown"
          to = metadata["to"] || "unknown"
          reason = metadata["reason"]
          label = "#{from} failed — falling back to #{to}"
          if reason, do: "#{label} (#{reason})", else: label

        _ ->
          metadata["step"]
      end

    telemetry_event = %{
      phase: phase,
      event: event,
      step: step,
      duration_ms: metadata["duration_ms"],
      steps: metadata["steps"],
      error: metadata["error"],
      at: DateTime.utc_now()
    }

    # Persist telemetry steps in deployment metadata so they survive page loads
    persist_telemetry_step(id, telemetry_event)

    Broadcaster.broadcast(:deployments, id, %{
      event: :telemetry,
      deployment_id: id,
      data: telemetry_event
    })

    json(conn, %{status: "ok"})
  end

  def push_telemetry(conn, %{"id" => _id}) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "Missing 'phase' or 'event' parameter"})
  end

  # --- Private helpers ---

  defp fetch_deployment(id) do
    # authz: internal API (VerifyInternalToken / capability grant); no user actor
    case Ash.get(OpsCenter.Domain.Deployment, id, authorize?: false) do
      {:ok, deployment} -> {:ok, deployment}
      {:error, _} -> {:error, :not_found}
    end
  end

  defp append_log_lines(deployment, new_lines) do
    current_log = deployment.log || ""
    updated_log = current_log <> new_lines

    do_update(deployment, %{log: updated_log})
  end

  defp build_status_attrs(status, params) do
    attrs = %{status: status}

    attrs =
      case Map.get(params, "error_message") do
        msg when is_binary(msg) and msg != "" -> Map.put(attrs, :error_message, msg)
        _ -> attrs
      end

    attrs =
      if status in [:completed, :failed] do
        Map.put(attrs, :completed_at, DateTime.utc_now())
      else
        attrs
      end

    # Calculate duration if we're completing and have a started_at
    attrs
  end

  defp persist_telemetry_step(id, telemetry_event) do
    case fetch_deployment(id) do
      {:ok, deployment} ->
        current_metadata = deployment.metadata || %{}
        steps = Map.get(current_metadata, "telemetry_steps", [])

        step_record = %{
          "phase" => telemetry_event.phase,
          "event" => telemetry_event.event,
          "step" => telemetry_event.step,
          "duration_ms" => telemetry_event.duration_ms,
          "steps" => telemetry_event.steps,
          "error" => telemetry_event.error,
          "at" => DateTime.to_iso8601(telemetry_event.at)
        }

        updated_metadata = Map.put(current_metadata, "telemetry_steps", steps ++ [step_record])
        do_update(deployment, %{metadata: updated_metadata})

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.warning("Failed to persist telemetry step: #{inspect(e)}")
      :ok
  end

  defp do_update(deployment, attrs) do
    deployment
    # authz: internal API (VerifyInternalToken / capability grant); no user actor
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
    |> Ash.update(authorize?: false)
  end

  defp notify_discord(deployment, status) do
    # authz: internal API (VerifyInternalToken / capability grant); no user actor
    case Ash.get(Project, deployment.project_id, authorize?: false) do
      {:ok, project} -> DiscordNotifier.notify_deploy(project, deployment, status)
      _ -> :ok
    end
  end

  # Verify all target servers have converged after the Build Agent
  # reports :completed. The Build Agent fires the callback after
  # server1 finishes — server2 may still be booting. This check
  # detects the gap so we can track it as a reliability issue.
  # The Reconciler.Loop will eventually converge server2 regardless.
  #
  # B-012: "converged" was `replica.health == :ok and swap_phase == :idle`.
  # The new shape is `replica.health == :ok and no open SwapAttempt`.
  # Same semantics during dual-write; this makes SwapAttempt the
  # source of truth for "is a swap in flight."
  defp check_server_convergence(deployment) do
    with {:ok, replicas} <-
           OpsCenter.Domain.ReplicaState
           |> Ash.Query.filter(project_id == ^deployment.project_id)
           # authz: internal API (VerifyInternalToken / capability grant); no user actor
           |> Ash.read(authorize?: false),
         {:ok, open_attempts} <-
           OpsCenter.Domain.SwapAttempt
           |> Ash.Query.filter(project_id == ^deployment.project_id and is_nil(ended_at))
           # authz: internal API (VerifyInternalToken / capability grant); no user actor
           |> Ash.read(authorize?: false) do
      open_by_server = MapSet.new(open_attempts, & &1.server_id)

      converged =
        Enum.count(replicas, fn r ->
          r.health == :ok and not MapSet.member?(open_by_server, r.server_id)
        end)

      total = length(replicas)

      if total > 0 and converged < total do
        Logger.warning(
          "Deployment #{deployment.id} marked :completed but only #{converged}/#{total} servers converged. " <>
            "Reconciler will finish convergence."
        )

        Broadcaster.broadcast(:deployments, deployment.id, %{
          event: :convergence_warning,
          converged: converged,
          total: total
        })
      end
    else
      _ ->
        :ok
    end
  end

  @allowed_prefixes ["ops_center", "build_agent", "fusebox"]

  @doc """
  Returns the network pool for a (project, server) pair.
  Used by Fusebox to derive the VM's fc-bridge IP from its artifact hash.
  """
  def network_pool(conn, %{"project_slug" => slug, "server_name" => server_name}) do
    # authz: internal API (VerifyInternalToken / capability grant); no user actor
    with {:ok, project} <- Project.by_slug(slug, authorize?: false),
         {:ok, server} <- Server.by_name(server_name, authorize?: false),
         {:ok, pool} <- ServerNetworkPool.for_replica(project.id, server.id, authorize?: false) do
      json(conn, %{
        base_ip: pool.base_ip,
        prefix_len: pool.prefix_len,
        pool_size: pool.pool_size
      })
    else
      {:error, %Ash.Error.Query.NotFound{}} ->
        conn |> put_status(:not_found) |> json(%{error: "pool_not_found"})

      {:error, reason} ->
        Logger.warning("Network pool lookup failed for #{slug}/#{server_name}: #{inspect(reason)}")

        conn |> put_status(:not_found) |> json(%{error: "pool_not_found"})
    end
  end

  @doc """
  Generic telemetry endpoint for cross-repository telemetry forwarding.

  Accepts either:
    - Single event: `{event_name, measurements, metadata}`
    - Batch (from TelemetryForwarder): `{events: [{event_name, measurements, metadata}]}`

  Re-emits via `:telemetry.execute/3` so OpsCenter's TelemetryHandler picks
  them up. Event name prefixes are whitelisted against injection.
  """
  def push_generic_telemetry(conn, %{"events" => events}) when is_list(events) do
    Enum.each(events, fn event_params ->
      emit_single_telemetry_event(event_params)
    end)

    json(conn, %{status: "ok", ingested: length(events)})
  rescue
    e ->
      Logger.warning("Generic telemetry batch endpoint error: #{inspect(e)}")
      conn |> put_status(:bad_request) |> json(%{error: "Invalid telemetry batch payload"})
  end

  def push_generic_telemetry(conn, params) do
    emit_single_telemetry_event(params)
    json(conn, %{status: "ok"})
  rescue
    e ->
      Logger.warning("Generic telemetry endpoint error: #{inspect(e)}")
      conn |> put_status(:bad_request) |> json(%{error: "Invalid telemetry payload"})
  end

  defp emit_single_telemetry_event(params) do
    raw_name = Map.get(params, "event_name", [])
    measurements = Map.get(params, "measurements", %{})
    metadata = Map.get(params, "metadata", %{})

    event_name = parse_event_name(raw_name)

    if event_name != [] do
      :telemetry.execute(event_name, measurements, metadata)
    end
  end

  defp parse_event_name(event_name) do
    if is_list(event_name) and length(event_name) > 0 do
      first = List.first(event_name)

      if is_binary(first) and first in @allowed_prefixes do
        Enum.map(event_name, fn
          s when is_binary(s) -> String.to_existing_atom(s)
          a when is_atom(a) -> a
        end)
      else
        []
      end
    else
      []
    end
  rescue
    # B-445: a sibling repo that emits an event whose atoms do not exist in
    # THIS build (the normal state during a rollout — fusebox deploys before
    # or after ops_center, never atomically) must cost exactly that one event.
    #
    # Before this rescue, `String.to_existing_atom/1` raised out of the
    # `Enum.each` in push_generic_telemetry/2, the function-level rescue caught
    # it, and the whole BATCH returned 400 — so one unknown event name silently
    # discarded every other event forwarded alongside it. That is a
    # cross-repo-deploy-ordering landmine, and it makes the failure look like
    # "telemetry is quiet" rather than "telemetry is being dropped".
    ArgumentError -> []
  end

  @doc """
  Ingests security events from Fusebox (Falco + PeriodicScanner).
  Manifest §3.6 contract: POST /api/internal/security/events
  """
  def push_security_events(conn, %{"events" => events}) when is_list(events) do
    OpsCenter.Security.EventHandler.ingest(events)
    json(conn, %{status: "ok", ingested: length(events)})
  rescue
    e ->
      Logger.warning("Security events endpoint error: #{inspect(e)}")
      conn |> put_status(:bad_request) |> json(%{error: "Invalid security events payload"})
  end

  def push_security_events(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "Missing events array"})
  end

  @doc """
  B-2829 (H9-P2): mint a short-lived host-SSH certificate for the `ops-agent`
  principal. This is the AGENT channel of the H9 design (B-2721): coding_agent
  coder sessions mint a cert per run instead of holding long-lived host
  credentials — agents leak their environment in any imaginable way, so the
  credential dies at expiry (≤4h) and a leaked session key alone is useless
  without the cert.

  Signed by the fleet SSH user CA (`FLEET_SSH_USER_CA`, delivered via the
  ops_center bundle binding — in-memory at boot, never on disk). The cert's
  principal is ALWAYS `ops-agent` (NOPASSWD sudo service account); root and
  human accounts are unreachable from here by construction.

  Contract: POST /api/internal/ssh-cert
    {"pubkey": "<openssh public key line>", "identity": "run-123", "ttl_seconds": 3600}
    → {"cert": "<pubkey>-cert.pub contents"}
  Errors: 400 invalid pubkey/identity/TTL; 503 CA not configured (fail closed).

  Auth (B-1452, 2026-11-25): ONLY an `:ssh_cert_minter` capability grant
  carrying `:mint_ssh_cert` (delivered as OPS_CENTER_SSH_CERT_TOKEN to projects
  with `"SSH_CERT_MINT" => "enabled"`). The shared `INTERNAL_API_TOKEN` is
  refused with 403: every tenant VM holds it, and a probe from the blog VM
  proved it reached this endpoint — any tenant could have minted a cert that is
  NOPASSWD sudo on every host.
  """
  def ssh_cert(conn, params) do
    case conn.assigns[:internal_grant] do
      %{grant_type: :ssh_cert_minter, capabilities: caps} = grant ->
        if :mint_ssh_cert in (caps || []),
          do: do_ssh_cert(conn, params, grant),
          else: ssh_cert_forbidden(conn, grant.subject)

      %{subject: subject} ->
        ssh_cert_forbidden(conn, subject)

      nil ->
        ssh_cert_forbidden(conn, "shared-bearer")
    end
  end

  defp ssh_cert_forbidden(conn, subject) do
    Logger.warning("SshCertSigner: refused ssh-cert mint for credential #{subject} from #{client_ip(conn)}")

    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: "requires an ssh_cert_minter capability grant"})
  end

  defp client_ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()

  defp do_ssh_cert(conn, params, grant) do
    pubkey = params["pubkey"]
    ttl = normalize_int(params["ttl_seconds"])
    identity = params["identity"]

    cond do
      not is_binary(pubkey) or String.trim(pubkey) == "" ->
        conn |> put_status(:bad_request) |> json(%{error: "pubkey is required"})

      not (is_nil(identity) or is_binary(identity)) ->
        conn |> put_status(:bad_request) |> json(%{error: "identity must be a string"})

      # ttl: normalize_int already yields nil-or-integer; a non-numeric string
      # arrives here as nil and gets the default TTL at the signer.

      true ->
        opts =
          Enum.reject([identity: identity && String.trim(identity), ttl_seconds: ttl], fn {_key, value} ->
            is_nil(value)
          end)

        case SshCertSigner.sign(String.trim(pubkey), opts) do
          {:ok, cert, meta} ->
            Logger.info(
              "SshCertSigner: minted host-SSH cert via internal API",
              grant_subject: grant.subject,
              identity: meta.identity,
              ttl: meta.valid_for,
              principal: meta.principal
            )

            json(conn, %{cert: cert})

          {:error, :invalid_pubkey} ->
            conn
            |> put_status(:bad_request)
            |> json(%{error: "pubkey is not a valid OpenSSH public key"})

          {:error, :ttl_too_long} ->
            conn |> put_status(:bad_request) |> json(%{error: "ttl_seconds exceeds the 4h cap"})

          {:error, :invalid_identity} ->
            conn
            |> put_status(:bad_request)
            |> json(%{error: "identity contains invalid characters"})

          {:error, :ca_not_configured} ->
            conn
            |> put_status(:service_unavailable)
            |> json(%{error: "FLEET_SSH_USER_CA not configured"})

          {:error, {:sign_failed, out}} ->
            Logger.error("SshCertSigner: sign failed via API: #{out}")
            conn |> put_status(:internal_server_error) |> json(%{error: "signing failed"})
        end
    end
  end

  @doc """
  B-2831 (H9-P1): the HOST-ADMIN roster for the Ansible `host_admins` role
  (B-2721/H9 — named human accounts are the SSH BACKUP path; agents use the
  short-lived cert channel).

  ops_center is the source of truth for admin membership: every core host's
  Ansible run reads this live, so there is no account-sync step to drift.
  Returns ACTIVE users flagged `ssh_host_admin` that carry a `github_username`
  (the role installs github.com/<username>.keys; removal by `github:<user>`
  marker is the off-boarding path).

  Contract: GET /api/internal/host-admins
    {"admins": [{"email", "github_username"}, ...]}
  """
  def host_admins(conn, _params) do
    admins =
      OpsCenter.Accounts.User
      |> Ash.Query.filter(
        platform_role == ^:admin and ssh_host_admin == ^true and status == ^:active and
          not is_nil(github_username)
      )
      # authz: internal API (VerifyInternalToken / capability grant); no user actor
      |> Ash.read!(authorize?: false)
      |> Enum.map(fn user ->
        %{email: to_string(user.email), github_username: user.github_username}
      end)

    json(conn, %{admins: admins})
  end

  @doc """
  Ingests external HTTPS probe results from the `server3` witness prober
  (B-118). server3 probes the public surface from genuinely *outside* the
  mesh and POSTs the batch back over WireGuard.

  Each result is landed on the SAME two surfaces the in-cluster
  `PublicEndpointProbe` writes — `[:ops_center, :probe, :https_result]`
  telemetry (→ SLI A `public_availability`) and a `PublicEndpointStatus`
  row — but tagged `vantage: :external`. Every downstream rule
  (`HaproxyBackendStale`, SLI-A burn-rate) therefore consumes the honest
  external view with no rule changes; the inside probe defers to it
  (`PublicEndpointProbe` freshness gate).

  Contract: POST /api/internal/probe-results
    {"results": [
      {"domain", "project_slug", "outcome": "ok"|"error",
       "status_code", "latency_ms", "probed_at" (ISO8601), "error"}, ...]}
  """
  def push_probe_results(conn, %{"results" => results}) when is_list(results) do
    ingested = Enum.count(results, &ingest_probe_result/1)
    json(conn, %{status: "ok", ingested: ingested})
  rescue
    e ->
      Logger.warning("Probe-results endpoint error: #{inspect(e)}")
      conn |> put_status(:bad_request) |> json(%{error: "Invalid probe-results payload"})
  end

  def push_probe_results(conn, _params) do
    conn |> put_status(:bad_request) |> json(%{error: "Missing results array"})
  end

  defp ingest_probe_result(%{"domain" => domain, "outcome" => outcome_str} = result)
       when is_binary(domain) and domain != "" do
    outcome = if outcome_str == "ok", do: :ok, else: :error
    status_code = normalize_int(Map.get(result, "status_code"))
    latency_ms = normalize_int(Map.get(result, "latency_ms")) || 0
    slug = Map.get(result, "project_slug")
    error = Map.get(result, "error")
    probed_at = parse_probed_at(Map.get(result, "probed_at"))

    :telemetry.execute(
      [:ops_center, :probe, :https_result],
      %{duration_ms: latency_ms, status_code: status_code},
      %{domain: domain, project_slug: slug, outcome: outcome, vantage: :external}
    )

    %{
      domain: domain,
      probed_at: probed_at,
      status_code: status_code,
      latency_ms: latency_ms,
      outcome: outcome,
      error: error,
      vantage: :external
    }
    # authz: internal API (VerifyInternalToken / capability grant); no user actor
    |> PublicEndpointStatus.record(authorize?: false)
    |> case do
      {:ok, _} ->
        true

      {:error, reason} ->
        Logger.warning("push_probe_results: failed to record domain=#{domain} reason=#{inspect(reason)}")

        false
    end
  end

  defp ingest_probe_result(_), do: false

  defp normalize_int(n) when is_integer(n), do: n

  defp normalize_int(n) when is_binary(n),
    do:
      (case Integer.parse(n) do
         {i, _} -> i
         _ -> nil
       end)

  defp normalize_int(_), do: nil

  defp parse_probed_at(ts) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> dt
      _ -> DateTime.utc_now()
    end
  end

  defp parse_probed_at(_), do: DateTime.utc_now()
end

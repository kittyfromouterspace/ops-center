defmodule OpsCenterWeb.Api.MetricsIngestController do
  @moduledoc """
  B-3252: `POST /api/internal/metrics` — the private metrics channel apps push
  to (`OpsCenter.Runtime.MetricsPusher`).

  ## Who may write what

    * **Only a capability grant.** `VerifyInternalToken` accepts either the
      fleet-wide shared bearer or a grant; this endpoint refuses the shared
      bearer with `403 grant_required`. Every tenant VM still holds that bearer
      until its project switches to grants (B-3250), so accepting it would let
      any tenant write any project's revenue numbers.
    * **Identity from the grant only.** The runtime heartbeat grant (B-1452)
      names exactly one {project, server, placement}; that is where the
      metrics are stored. The payload carries no identity, and anything it
      claims is ignored. The heartbeat identity IS the metrics identity: the
      operator chose to push over the heartbeat channel (2026-11-29).

  ## What is accepted

  The v1 schema, checked by `OpsCenter.Runtime.Metrics.validate_payload/1` — the
  same function the pusher runs before sending, so the two can never disagree.
  A violation rejects the WHOLE push with `422` and the reason (never half
  stored). Bodies over the schema's byte limit get `413`. At most 3 pushes
  per grant per minute are accepted (the pusher sends one); more get `429`.
  Storage is per-minute replace, so even a duplicate cannot double a value.

  Runs on the shared Repo pool on purpose: business metrics must never compete
  with the heartbeat path's control-plane pool (B-734).
  """

  use OpsCenterWeb, :controller

  alias OpsCenter.AppMetrics
  alias OpsCenter.Runtime.Metrics

  require Logger

  @pushes_per_minute 3

  def create(conn, _params) do
    with {:ok, grant} <- require_grant(conn),
         :ok <- require_capability(grant),
         :ok <- check_size(conn),
         :ok <- throttle(grant),
         payload = conn.body_params,
         :ok <- validate(payload),
         {:ok, stored} <- AppMetrics.record(identity(grant), payload, DateTime.utc_now()) do
      conn
      |> put_status(202)
      |> json(%{ok: true, stored: stored})
    else
      {:error, status, reason} ->
        conn
        |> put_status(status)
        |> json(%{ok: false, error: reason})

      {:error, reason} ->
        Logger.warning("MetricsIngest: store failed: #{inspect(reason)}")

        conn
        |> put_status(500)
        |> json(%{ok: false, error: "store_failed"})
    end
  end

  defp require_grant(conn) do
    case conn.assigns[:internal_grant] do
      nil -> {:error, 403, "grant_required"}
      grant -> {:ok, grant}
    end
  end

  defp require_capability(%{grant_type: :runtime_heartbeat, capabilities: caps, slug: slug, server_name: server})
       when is_binary(slug) and is_binary(server) do
    if :heartbeat_write in (caps || []), do: :ok, else: {:error, 403, "missing_capability"}
  end

  defp require_capability(_grant), do: {:error, 403, "not_a_runtime_grant"}

  defp identity(grant), do: {grant.slug, grant.server_name, grant.placement_name || ""}

  defp check_size(conn) do
    limit = Metrics.limits().max_body_bytes

    case get_req_header(conn, "content-length") do
      [len] ->
        case Integer.parse(len) do
          {n, ""} when n > limit -> {:error, 413, "body over #{limit} bytes"}
          _ -> :ok
        end

      _ ->
        :ok
    end
  end

  defp validate(payload) do
    case Metrics.validate_payload(payload) do
      :ok -> :ok
      {:error, reason} -> {:error, 422, reason}
    end
  end

  # Per-grant budget on the app's supervised Hammer limiter (shared across
  # nodes' requests to this node; per-minute replace in storage bounds the rest).
  @doc false
  def throttle(grant) do
    case OpsCenter.RateLimiter.hit(
           "rl:metrics_ingest:grant:#{grant.id}",
           60_000,
           @pushes_per_minute
         ) do
      {:allow, _} -> :ok
      _ -> {:error, 429, "at most #{@pushes_per_minute} pushes per minute"}
    end
  end
end

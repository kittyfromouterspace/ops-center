defmodule OpsCenterWeb.Api.ProjectNodeStatusController do
  @moduledoc """
  Ingests a project node's status (B-436) — a host owned by one project, off the
  mesh, with no fusebox, so it can't ride the normal heartbeat.

  E.g. a project reports its node's `status.json`
  here. Auth: the same `INTERNAL_API_TOKEN` bearer (the `:internal_api`
  pipeline). One upserted `ProjectNodeStatus` row per node; `reported_at` is
  stamped server-side. Best-effort: rejects a malformed payload loud, never
  500-storms the reporter.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.ProjectNodeStatus

  require Logger

  def report(conn, params) do
    with {:ok, node} <- fetch_string(params, "node"),
         status when is_map(status) <- Map.get(params, "status", %{}),
         {:ok, _row} <- upsert(node, params, status) do
      json(conn, %{status: "ok"})
    else
      {:error, msg} when is_binary(msg) ->
        conn |> put_status(:bad_request) |> json(%{error: msg})

      {:error, %Ash.Error.Invalid{} = err} ->
        Logger.warning("project_node_status invalid: #{Exception.message(err)}")
        conn |> put_status(:unprocessable_entity) |> json(%{error: "invalid_payload"})

      other ->
        Logger.warning("project_node_status unexpected: #{inspect(other)}")
        conn |> put_status(:internal_server_error) |> json(%{error: "internal"})
    end
  end

  defp upsert(node, params, status) do
    ProjectNodeStatus.upsert_for_node(
      %{
        node: node,
        project_slug: string_or_nil(Map.get(params, "project_slug")),
        needs_login: bool_field(status, "needs_login"),
        last_success_at: dt_field(status, "last_success_at"),
        last_run_at: dt_field(status, "last_run_at"),
        last_error: string_or_nil(Map.get(status, "last_error")),
        consecutive_failures: int_field(status, "consecutive_failures"),
        reported_at: DateTime.truncate(DateTime.utc_now(), :second),
        # Top-level, not inside `status`: how often the FLEET probes this node is
        # the reporter's knowledge, not the box's; it is the floor for any
        # staleness threshold. Absent from an older reporter ⇒ nil ⇒ default.
        report_cadence_seconds: pos_int_field(params, "report_cadence_seconds"),
        # The box's own periodic self-report, stored whole so a field we
        # don't read yet is still there when we want it.
        telemetry: map_field(params, "telemetry"),
        last_observed_at: observed_at(params),
        raw: status
      },
      # authz: internal API (VerifyInternalToken); node reporter has no user actor
      authorize?: false
    )
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp fetch_string(params, key) do
    case Map.get(params, key) do
      v when is_binary(v) and v != "" -> {:ok, v}
      _ -> {:error, "missing_or_blank:#{key}"}
    end
  end

  defp string_or_nil(v) when is_binary(v) and v != "", do: v
  defp string_or_nil(_), do: nil

  defp bool_field(map, key) do
    case Map.get(map, key) do
      b when is_boolean(b) -> b
      _ -> nil
    end
  end

  defp map_field(params, key) do
    case Map.get(params, key) do
      m when is_map(m) -> m
      _ -> %{}
    end
  end

  # Liveness comes from the telemetry's OWN timestamp, not from when we received
  # it: a fresh POST carrying a two-hour-old `generated_at` means we are
  # replaying a cached file, and that difference is the whole point of the field.
  defp observed_at(params) do
    case Map.get(params, "telemetry") do
      m when is_map(m) -> dt_field(m, "generated_at")
      _ -> nil
    end
  end

  # A cadence is only meaningful as a positive count of seconds; 0 or negative is
  # a reporter bug, and storing it would derive a nonsense threshold.
  defp pos_int_field(map, key) do
    case int_field(map, key) do
      n when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  defp int_field(map, key) do
    case Map.get(map, key) do
      n when is_integer(n) -> n
      n when is_float(n) -> trunc(n)
      _ -> nil
    end
  end

  defp dt_field(map, key) do
    with s when is_binary(s) <- Map.get(map, key),
         {:ok, dt, _} <- DateTime.from_iso8601(s) do
      DateTime.truncate(dt, :second)
    else
      _ -> nil
    end
  end
end

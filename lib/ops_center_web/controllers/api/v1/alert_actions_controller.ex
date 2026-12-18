defmodule OpsCenterWeb.Api.V1.AlertActionsController do
  @moduledoc """
  B-159: mobile write API for alert triage — `POST /api/v1/alerts/:id/…`.

  Thin plain-JSON wrappers over the existing `Alert` update actions
  (`:acknowledge`, `:extend_ack`, `:clear_ack`, `:resolve`). All domain rules
  live in the resource: the `AckWindow` validation (deadline in the future,
  ≤ 7 days, reason required past 30 minutes) and the policies (write is
  admin-only) run unchanged — the controller only maps params and errors:

    * 200 — the updated alert (the triage-relevant subset)
    * 403 — policy denial (`Ash.Error.Forbidden`)
    * 404 — no such alert
    * 422 — validation failure (bad timestamp, expired deadline, missing reason)

  Like `/me` this is transport-by-shape (B-158): an action, not a resource
  document, so it ships as plain JSON ahead of the `JsonApiRouter` forward.
  """
  use OpsCenterWeb, :controller

  alias Ash.Error.Query.NotFound
  alias OpsCenter.Domain.Alert

  require Logger

  def acknowledge(conn, %{"id" => id} = params) do
    run(conn, id, :acknowledge, %{
      acknowledged_until: Map.get(params, "acknowledged_until"),
      ack_reason: Map.get(params, "ack_reason")
    })
  end

  def extend_ack(conn, %{"id" => id} = params) do
    run(conn, id, :extend_ack, %{
      acknowledged_until: Map.get(params, "acknowledged_until"),
      ack_reason: Map.get(params, "ack_reason")
    })
  end

  def clear_ack(conn, %{"id" => id}) do
    run(conn, id, :clear_ack, %{})
  end

  def resolve(conn, %{"id" => id}) do
    run(conn, id, :resolve, %{})
  end

  # Authorized get first (read policy: admin/user/related member) so a missing
  # or invisible alert is 404 rather than a confusing policy error; then the
  # action itself, where the resource's own policies and validation decide.
  defp run(conn, id, action, args) do
    user = conn.assigns.current_user

    case Ash.get(Alert, id, actor: user) do
      {:ok, alert} ->
        case alert
             |> Ash.Changeset.for_update(action, args, actor: user)
             |> Ash.update() do
          {:ok, updated} ->
            json(conn, alert_body(updated))

          {:error, error} ->
            render_error(conn, error, action)
        end

      {:error, error} ->
        render_error(conn, error, :get)
    end
  end

  defp alert_body(alert) do
    %{
      "id" => alert.id,
      "service_name" => alert.service_name,
      "alert_type" => to_string(alert.alert_type),
      "severity" => to_string(alert.severity),
      "status" => to_string(alert.status),
      "message" => alert.message,
      "acknowledged_at" => iso8601(alert.acknowledged_at),
      "acknowledged_until" => iso8601(alert.acknowledged_until),
      "ack_reason" => alert.ack_reason
    }
  end

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  # Policy denials are 403; a nonexistent alert is 404 (Ash surfaces the
  # not-found both bare and wrapped under the Invalid class, depending on
  # the code path — 404 either way); everything else (cast failure,
  # AckWindow) is 422 with the generic message — the detailed errors go to
  # the log, not to the caller.
  defp render_error(conn, %Ash.Error.Forbidden{}, _phase) do
    conn |> put_status(:forbidden) |> json(%{"error" => "not authorized"})
  end

  defp render_error(conn, %NotFound{}, _phase) do
    conn |> put_status(:not_found) |> json(%{"error" => "alert not found"})
  end

  defp render_error(conn, %Ash.Error.Invalid{errors: [%NotFound{} | _]}, _phase) do
    conn |> put_status(:not_found) |> json(%{"error" => "alert not found"})
  end

  defp render_error(conn, error, phase) do
    Logger.warning("alert #{phase} failed: #{inspect(error)}")

    conn |> put_status(:unprocessable_entity) |> json(%{"error" => "validation failed"})
  end
end

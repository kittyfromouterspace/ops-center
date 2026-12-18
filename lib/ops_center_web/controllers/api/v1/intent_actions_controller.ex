defmodule OpsCenterWeb.Api.V1.IntentActionsController do
  @moduledoc """
  B-159: mobile write API for the deploy pause lever —
  `POST /api/v1/projects/:id/intent/{pause,resume}`.

  `:id` is the *project* id, matching the operator's mental model; the
  `ProjectIntent` row behind it is looked up by the existing `:pause`/`:resume`
  generic actions. Those actions are the only sanctioned writers of `paused`
  (the webhook upsert deliberately keeps it out of `upsert_fields`, manifest
  invariant 7), so the controller adds nothing: authorization stays the
  admin-only policy on the actions, and the string result is relayed.

    * 200 — `{"status": "ok", "message": …}`
    * 403 — policy denial (non-admin)
    * 404 — no intent row for that project
  """
  use OpsCenterWeb, :controller

  alias Ash.Error.Query.NotFound
  alias OpsCenter.Domain.ProjectIntent

  require Logger

  def pause(conn, %{"id" => project_id}) do
    run(conn, :pause, project_id)
  end

  def resume(conn, %{"id" => project_id}) do
    run(conn, :resume, project_id)
  end

  # Authorized read first (read policy: admin/user/related member) so a
  # project with no intent row is 404 rather than a wrapper error leaking out
  # of `set_paused/3` inside the generic action; then the lever itself, where
  # the resource's admin-only policy decides.
  defp run(conn, action, project_id) do
    user = conn.assigns.current_user

    case ProjectIntent.for_project(project_id, actor: user) do
      {:ok, _intent} ->
        case apply(ProjectIntent, action, [project_id, [actor: user]]) do
          {:ok, message} ->
            json(conn, %{"status" => "ok", "message" => message})

          {:error, error} ->
            render_error(conn, error)
        end

      {:error, error} ->
        render_error(conn, error)
    end
  end

  defp render_error(conn, %Ash.Error.Forbidden{}) do
    conn |> put_status(:forbidden) |> json(%{"error" => "not authorized"})
  end

  # Ash surfaces a read not-found both bare and wrapped under the Invalid
  # class — 404 either way.
  defp render_error(conn, %NotFound{}) do
    conn |> put_status(:not_found) |> json(%{"error" => "no intent for this project"})
  end

  defp render_error(conn, %Ash.Error.Invalid{errors: [%NotFound{} | _]}) do
    conn |> put_status(:not_found) |> json(%{"error" => "no intent for this project"})
  end

  defp render_error(conn, error) do
    Logger.warning("intent pause/resume failed: #{inspect(error)}")

    conn |> put_status(:unprocessable_entity) |> json(%{"error" => "failed to update intent"})
  end
end

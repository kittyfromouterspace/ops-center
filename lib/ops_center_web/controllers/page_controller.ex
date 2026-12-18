defmodule OpsCenterWeb.PageController do
  use OpsCenterWeb, :controller

  alias OpsCenter.Ash.SafeRead
  alias OpsCenter.Domain.Project

  def redirect_projects_index(conn, _params) do
    redirect(conn, to: "/missions")
  end

  def redirect_project_by_id(conn, %{"id" => id}) do
    case SafeRead.get(Project, id, actor: conn.assigns[:current_user]) do
      {:ok, project} when not is_nil(project) ->
        redirect(conn, to: "/missions/#{project.slug}")

      _ ->
        conn
        |> put_resp_content_type("text/html")
        |> send_resp(404, "Project not found")
    end
  end
end

defmodule OpsCenterWeb.MovedController do
  @moduledoc """
  Pages that moved in the navigation rework (B-5397). Each old path answers
  301 with its new place, keeping the query string, so bookmarks and links
  in old messages keep working. Kept indefinitely, like the `/projects`
  redirects.
  """
  use OpsCenterWeb, :controller

  # old path => {new path, tab query or nil}
  @moved %{
    "/dashboard" => {"/alerts", nil},
    "/atlas" => {"/servers", "services"},
    "/vms" => {"/servers", "vms"},
    "/build" => {"/deployments", "builds"},
    "/backups" => {"/databases", "backups"},
    "/log-analysis" => {"/logs", "findings"},
    "/dispatch-audit" => {"/audit", nil}
  }

  @doc "The old paths, for the router."
  def paths, do: Map.keys(@moved)

  # An old finding link (`/log-analysis?id=X`, kept in agent memory entries)
  # goes to the finding itself.
  def show(%{request_path: "/log-analysis"} = conn, %{"id" => id}) when id != "" do
    conn
    |> put_status(:moved_permanently)
    |> redirect(to: "/log-analysis/#{URI.encode_www_form(id)}")
  end

  def show(conn, _params) do
    {path, tab} = Map.fetch!(@moved, conn.request_path)

    query =
      [tab && "tab=#{tab}", conn.query_string != "" && conn.query_string]
      |> Enum.filter(& &1)
      |> Enum.join("&")

    conn
    |> put_status(:moved_permanently)
    |> redirect(to: if(query == "", do: path, else: "#{path}?#{query}"))
  end
end

defmodule OpsCenterWeb.Api.V1.NotificationPreferencesController do
  @moduledoc """
  B-2317: the caller's own push preferences, for the phone and the web.

    * `GET /api/v1/notification-preferences` — the caller's rows, plus the valid
      `categories` and `tiers` so a client can render the form.
    * `PUT /api/v1/notification-preferences` — create or replace one row. Body:
      `project` (slug, or null/absent for the default row), `min_tier`
      (`page` | `notify` | `off`), `categories` (list, or null for all),
      `include_affected` (bool). Idempotent: one row per (caller, project).
    * `DELETE /api/v1/notification-preferences/:id` — drop a row; the project
      falls back to the default row, the default row to the built-in defaults.

  Always self-scoped: the resource pins every row to the actor.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Domain.NotificationPreference
  alias OpsCenter.Domain.Project
  alias OpsCenter.Monitoring.Category

  require Ash.Query
  require Logger

  def index(conn, _params) do
    user = conn.assigns.current_user

    rows =
      NotificationPreference
      |> Ash.Query.filter(user_id == ^user.id)
      |> Ash.Query.load(:project)
      |> Ash.read!(actor: user)

    json(conn, %{
      "data" => Enum.map(rows, &body/1),
      "categories" => Enum.map(Category.all(), &Atom.to_string/1),
      "tiers" => Enum.map(NotificationPreference.tiers(), &Atom.to_string/1)
    })
  end

  def update(conn, params) do
    user = conn.assigns.current_user

    with {:ok, project_id} <- project_id(params["project"], user),
         {:ok, attrs} <- attrs(params),
         {:ok, row} <-
           NotificationPreference.set(Map.put(attrs, :project_id, project_id), actor: user) do
      json(conn, body(Ash.load!(row, :project, actor: user)))
    else
      {:error, :unknown_project} ->
        conn |> put_status(:unprocessable_entity) |> json(%{"error" => "unknown project"})

      {:error, {:invalid, field}} ->
        conn |> put_status(:unprocessable_entity) |> json(%{"error" => "invalid #{field}"})

      {:error, error} ->
        Logger.warning("notification preference update failed: #{inspect(error)}")

        conn
        |> put_status(:unprocessable_entity)
        |> json(%{"error" => "failed to save preference"})
    end
  end

  def delete(conn, %{"id" => id}) do
    user = conn.assigns.current_user

    with {:ok, row} <- Ash.get(NotificationPreference, id, actor: user),
         :ok <- Ash.destroy(row, actor: user) do
      send_resp(conn, :no_content, "")
    else
      _ -> conn |> put_status(:not_found) |> json(%{"error" => "preference not found"})
    end
  end

  defp project_id(slug, _user) when slug in [nil, ""], do: {:ok, nil}

  defp project_id(slug, user) when is_binary(slug) do
    case Project.by_slug(slug, actor: user) do
      {:ok, %Project{id: id}} -> {:ok, id}
      _ -> {:error, :unknown_project}
    end
  end

  defp project_id(_, _), do: {:error, :unknown_project}

  defp attrs(params) do
    with {:ok, tier} <- tier(Map.get(params, "min_tier", "notify")),
         {:ok, categories} <- categories(params["categories"]) do
      {:ok,
       %{
         min_tier: tier,
         categories: categories,
         include_affected: params["include_affected"] == true
       }}
    end
  end

  defp tier(value) do
    case Enum.find(NotificationPreference.tiers(), &(Atom.to_string(&1) == value)) do
      nil -> {:error, {:invalid, "min_tier"}}
      tier -> {:ok, tier}
    end
  end

  defp categories(nil), do: {:ok, nil}

  defp categories(list) when is_list(list) do
    known = Map.new(Category.all(), &{Atom.to_string(&1), &1})
    parsed = Enum.map(list, &Map.get(known, &1))
    if Enum.any?(parsed, &is_nil/1), do: {:error, {:invalid, "categories"}}, else: {:ok, parsed}
  end

  defp categories(_), do: {:error, {:invalid, "categories"}}

  defp project_slug(%Project{slug: slug}), do: slug
  defp project_slug(_), do: nil

  defp body(row) do
    %{
      "id" => row.id,
      "project" => project_slug(row.project),
      "min_tier" => Atom.to_string(row.min_tier),
      "categories" => row.categories && Enum.map(row.categories, &Atom.to_string/1),
      "include_affected" => row.include_affected
    }
  end
end

defmodule OpsCenterWeb.Api.V1.MeController do
  @moduledoc """
  `GET /api/v1/me` — the authenticated caller's identity + project access, for
  federated fleet tools (the agent harness, B-476).

  Self-scoped: it returns the *caller's own* context (resolved from the actor
  loaded by the `:api` pipeline), never an admin lookup of other users. A
  bespoke identity envelope, so — like `/api/v1/drift` and
  `/api/v1/mission-control` — it ships as plain JSON rather than a JSON:API
  resource (B-158 transport-by-shape).

  `projects` lists the caller's explicit `ProjectMembership` rows (slug + name +
  role). `platform_role` conveys breadth: `:admin` / `:user` have full-platform
  access regardless of memberships; `:mission_user` is scoped to the listed
  projects. Consumers gate on `platform_role` for the admin/user case.
  """
  use OpsCenterWeb, :controller

  alias OpsCenter.Ash.SafeRead
  alias OpsCenterWeb.Api.V1.Serializer

  require Ash.Query

  def index(conn, _params) do
    json(conn, identity(conn.assigns.current_user))
  end

  @doc """
  The identity envelope for an already-authenticated user.

  Shared with the watch surface (`/api/v1/watch/me`) so the forge can resolve
  a watch credential to the same human without widening the watch token onto
  the general `:api` pipeline.
  """
  def identity(user), do: Serializer.me(user, memberships(user))

  # The caller's memberships with their project loaded (slug + name). Read
  # unauthorized because the caller is already authenticated and this is
  # strictly their own rows (filtered by user_id) — mirrors
  # `OpsCenterWeb.Live.AuthHelpers.load_memberships/1`.
  defp memberships(user) do
    case OpsCenter.Domain.ProjectMembership
         |> Ash.Query.filter(user_id == ^user.id)
         |> Ash.Query.load(:project)
         # authz: the caller's own memberships (filtered by user_id)
         |> SafeRead.read(authorize?: false) do
      {:ok, ms} -> ms
      _ -> []
    end
  end
end

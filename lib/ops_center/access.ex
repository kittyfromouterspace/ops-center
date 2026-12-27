defmodule OpsCenter.Access do
  @moduledoc """
  B-4846: who may see which tenant's data.

    * A **fleet operator** sees every project and host-level data (host logs,
      HAProxy, the raw VM inventory, Patroni). That is a platform `:admin`, and
      — only when the install opts in with `USER_ROLE_SCOPE=fleet` — every
      `:user`. The default (`:member`) treats `:user` like a tenant: it sees
      the projects it is a member of.
    * Anyone else reaches a project through a `ProjectMembership`.
    * Writes to the cross-project memory pools (`ops`, `shared`, `group:*`)
      need an admin or an `agent_principal` key: every agent loads those pools
      at task start, so they are a cross-tenant injection channel.
  """

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership

  require Ash.Query

  @doc "`:fleet` (every :user is an operator) or `:member` (default)."
  @spec user_role_scope() :: :fleet | :member
  def user_role_scope do
    case Application.get_env(:ops_center, :user_role_scope, :member) do
      :fleet -> :fleet
      _ -> :member
    end
  end

  @spec admin?(term()) :: boolean()
  def admin?(actor), do: role(actor) == :admin

  @spec fleet_operator?(term()) :: boolean()
  def fleet_operator?(actor) do
    case role(actor) do
      :admin -> true
      :user -> user_role_scope() == :fleet
      _ -> false
    end
  end

  @doc """
  B-5423: may `actor` read the whole planning backlog? An admin, a platform
  `:user`, or a key flagged `agent_principal` (the ops agent's key is a
  mission user with that flag: it files and claims tickets with no mission).

  Everyone else, i.e. a mission user, reads a ticket only through a
  `ProjectMembership` on one of the ticket's missions. That half is a policy
  filter on the planning resources, so the database applies it.
  """
  @spec backlog_staff?(term()) :: boolean()
  def backlog_staff?(actor) do
    role(actor) in [:admin, :user] or Map.get(actor || %{}, :agent_principal) == true
  end

  @doc """
  B-5423: may `actor` send a ticket to mission `slug`? A fleet operator may
  send to any mission; anyone else needs a membership that is more than
  viewer.
  """
  @spec mission_contributor?(term(), String.t() | nil) :: boolean()
  def mission_contributor?(actor, slug) when is_binary(slug) do
    fleet_operator?(actor) or member_of_slug?(actor, slug, [:owner, :admin, :member])
  end

  def mission_contributor?(_actor, _slug), do: false

  @doc "True when `actor` may see project `slug` (a fleet operator, or a member)."
  @spec project_access?(term(), String.t() | nil) :: boolean()
  def project_access?(actor, slug) when is_binary(slug) do
    fleet_operator?(actor) or member_of_slug?(actor, slug)
  end

  def project_access?(_actor, _slug), do: false

  @doc """
  `:all` for a fleet operator, else the set of project slugs `actor` is a
  member of. Used to scope cross-project summaries.
  """
  @spec accessible_slugs(term()) :: :all | MapSet.t(String.t())
  def accessible_slugs(actor) do
    cond do
      fleet_operator?(actor) ->
        :all

      id = actor_id(actor) ->
        ProjectMembership
        |> Ash.Query.filter(user_id == ^id)
        |> Ash.Query.load(:project)
        |> Ash.read!(authorize?: false)
        |> Enum.flat_map(fn
          %{project: %{slug: slug}} when is_binary(slug) -> [slug]
          _ -> []
        end)
        |> MapSet.new()

      true ->
        MapSet.new()
    end
  end

  @doc "Keep only rows whose `key` names a project `actor` may see."
  @spec scope_rows([map()], term(), term()) :: [map()]
  def scope_rows(rows, actor, key \\ "project") do
    case accessible_slugs(actor) do
      :all -> rows
      slugs -> Enum.filter(rows, &MapSet.member?(slugs, Map.get(&1, key)))
    end
  end

  @doc "May `actor` READ memory addressed as `address` (project slug or pool)?"
  @spec memory_read?(term(), String.t()) :: boolean()
  def memory_read?(actor, address) do
    case address do
      "shared" -> actor_id(actor) != nil
      "ops" -> actor_id(actor) != nil
      "group:" <> _ -> fleet_operator?(actor)
      slug -> project_access?(actor, slug)
    end
  end

  @doc "May `actor` WRITE memory addressed as `address`?"
  @spec memory_write?(term(), String.t()) :: boolean()
  def memory_write?(actor, address) do
    case address do
      pool when pool in ["shared", "ops"] -> pool_writer?(actor)
      "group:" <> _ -> pool_writer?(actor)
      slug -> project_access?(actor, slug)
    end
  end

  defp pool_writer?(actor), do: admin?(actor) or Map.get(actor || %{}, :agent_principal) == true

  defp member_of_slug?(actor, slug, roles \\ [:owner, :admin, :member, :viewer]) do
    with id when is_binary(id) <- actor_id(actor),
         {:ok, %{id: project_id}} <-
           Project.by_slug(slug, authorize?: false, not_found_error?: false) do
      ProjectMembership
      |> Ash.Query.filter(user_id == ^id and project_id == ^project_id and role in ^roles)
      |> Ash.exists?(authorize?: false)
    else
      _ -> false
    end
  end

  defp role(%{platform_role: role}), do: role
  defp role(_), do: nil

  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(_), do: nil
end

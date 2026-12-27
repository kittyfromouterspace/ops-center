defmodule OpsCenter.Planning.TicketOwner do
  @moduledoc """
  The per-mission ticket owner (B-5423): the default assignee of a ticket a
  member sends to that mission.

  Stored as `Project.ticket_owner_id`, a user id, and not in `Project.config`:
  config keys are exported to the mission's VM as environment variables and
  are part of the config hash, so a setting there would leak a user id into
  the guest and trigger a config apply.
  """

  alias OpsCenter.Domain.Project
  alias OpsCenter.Planning.Assignment

  require Ash.Query

  @doc """
  Set (or, with `nil`, clear) the ticket owner of mission `slug` by e-mail
  address. The owner must be an active admin or platform user. Only a platform
  admin may call this; the Project policy decides.
  """
  @spec set(String.t(), String.t() | nil, term()) :: {:ok, Project.t()} | {:error, term()}
  def set(slug, email, actor) do
    with {:ok, project} <- fetch_project(slug),
         {:ok, user_id} <- staff_id(email) do
      project
      |> Ash.Changeset.for_update(:set_ticket_owner, %{ticket_owner_id: user_id}, actor: actor)
      |> Ash.update()
    end
  end

  @doc "The ticket owner of `project` if they can be assigned `item` right now, else nil."
  @spec assignee_for(Project.t(), term()) :: String.t() | nil
  def assignee_for(%{ticket_owner_id: owner_id}, item) when is_binary(owner_id) do
    case Assignment.resolve_id(owner_id, item) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  def assignee_for(_project, _item), do: nil

  defp fetch_project(slug) when is_binary(slug) do
    # authz: the update below is authorized with the actor.
    case Project.by_slug(slug, authorize?: false, not_found_error?: false) do
      {:ok, %Project{} = project} -> {:ok, project}
      _ -> {:error, "No mission with the slug #{inspect(slug)}."}
    end
  end

  defp fetch_project(_slug), do: {:error, "A mission slug is required."}

  defp staff_id(nil), do: {:ok, nil}

  defp staff_id(email) when is_binary(email) do
    address = String.trim(email)

    # authz: only tells an admin whether the address is an active staff user.
    Assignment.query()
    |> Ash.Query.filter(email == ^address and platform_role in [:admin, :user])
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %{id: id}} -> {:ok, id}
      _ -> {:error, "The ticket owner must be an active admin or platform user."}
    end
  end
end

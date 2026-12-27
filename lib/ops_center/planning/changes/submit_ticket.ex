defmodule OpsCenter.Planning.Changes.SubmitTicket do
  @moduledoc """
  The server side of `BacklogItem :submit` (B-5423).

  The caller gives a title, a body, one mission and optionally an assignee.
  This sets the rest: the requester, neutral scores, `needs_triage`, the link
  to the mission, and the assignee (the one named, else the mission's ticket
  owner, else nobody). It also applies the per-user rate limit.
  """

  use Ash.Resource.Change

  alias Ash.Changeset
  alias OpsCenter.Domain.Project
  alias OpsCenter.Planning.Assignment
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.TicketOwner

  @window_ms to_timeout(hour: 1)
  @default_limit 30

  @doc "Submits allowed per user per hour."
  @spec limit() :: pos_integer()
  def limit, do: Application.get_env(:ops_center, :ticket_submit_limit, @default_limit)

  @impl true
  def change(changeset, _opts, context) do
    actor = context.actor
    slug = Changeset.get_argument(changeset, :project)

    changeset
    |> Changeset.force_change_attributes(%{
      status: :open,
      impact: 3,
      complexity: 3,
      needs_triage: true,
      requester_id: actor_id(actor)
    })
    |> Changeset.before_action(fn changeset ->
      with {:ok, project} <- fetch_project(slug),
           :ok <- check_rate(actor) do
        changeset
        |> Changeset.put_context(:submit_project, project)
        |> Changeset.manage_relationship(:projects, [project], type: :append)
      else
        {:error, message} -> Changeset.add_error(changeset, field: :project, message: message)
      end
    end)
    |> Changeset.after_action(fn changeset, item ->
      assign(item, changeset, actor)
    end)
  end

  # Runs after the policy let the caller through, so a refused caller does not
  # use up anyone's allowance.
  defp check_rate(actor) do
    limit = limit()

    case OpsCenter.RateLimiter.hit("rl:ticket_submit:#{actor_id(actor)}", @window_ms, limit) do
      {:allow, _count} ->
        :ok

      {:deny, _retry_ms} ->
        {:error, "You have sent #{limit} tickets in the last hour. Try again later."}
    end
  end

  defp fetch_project(slug) do
    # authz: the :submit policy already decided the caller may send to `slug`.
    case Project.by_slug(slug, authorize?: false, not_found_error?: false) do
      {:ok, %Project{} = project} -> {:ok, project}
      _ -> {:error, "No mission with that slug."}
    end
  end

  defp assign(item, changeset, actor) do
    project = changeset.context[:submit_project]

    case Changeset.get_argument(changeset, :to) do
      nil ->
        case TicketOwner.assignee_for(project, item) do
          nil -> {:ok, item}
          owner_id -> assign_to(item, owner_id, nil, "ticket_owner", actor)
        end

      to ->
        case Assignment.resolve(to, actor, item) do
          {:ok, user_id} ->
            assign_to(
              item,
              user_id,
              Changeset.get_argument(changeset, :to_agent),
              "action",
              actor
            )

          :error ->
            {:error,
             Ash.Error.Changes.InvalidArgument.exception(
               field: :to,
               message: Assignment.refused_message()
             )}
        end
    end
  end

  defp assign_to(item, user_id, agent, via, actor) do
    # authz: the caller may assign their own new ticket; the assignee was
    # checked by Assignment.
    BacklogItem.assign_to_user(item, %{},
      actor: actor,
      authorize?: false,
      private_arguments: %{user_id: user_id, to_agent: agent, via: via}
    )
  end

  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(_), do: nil
end

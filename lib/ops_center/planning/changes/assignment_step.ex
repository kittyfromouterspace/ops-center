defmodule OpsCenter.Planning.Changes.AssignmentStep do
  @moduledoc """
  One step of a ticket's assignment (B-5422): `:assign`, `:unassign`,
  `:accept` or `:decline`, chosen with the `:step` option.

  Each step sets the assignment fields and writes one activity row naming the
  actor and the other party by user id. Unlike `LogBacklogActivity`, a failed
  activity write fails the step: the trail is how the other party learns what
  happened.

  `metadata["via"] == "action"` follows the B-78 convention; `"page"` is
  written only by the ticket page.
  """

  use Ash.Resource.Change

  alias Ash.Changeset
  alias OpsCenter.Planning.Assignment
  alias OpsCenter.Planning.BacklogActivity

  @impl true
  def change(changeset, opts, context) do
    actor_id = actor_id(context.actor)

    case Keyword.fetch!(opts, :step) do
      :assign -> assign(changeset, context.actor, actor_id, opts[:by] || :address)
      :withdraw -> withdraw(changeset, actor_id)
      :unassign -> unassign(changeset, actor_id)
      :accept -> accept(changeset, actor_id)
      :decline -> decline(changeset, actor_id)
    end
  end

  defp assign(changeset, actor, actor_id, by) do
    changeset
    |> Changeset.before_action(fn changeset ->
      item = changeset.data

      resolved =
        case by do
          :id -> Assignment.resolve_id(Changeset.get_argument(changeset, :user_id), item)
          :address -> Assignment.resolve(Changeset.get_argument(changeset, :to), actor, item)
        end

      case resolved do
        {:ok, assignee_id} ->
          agent = blank_to_nil(Changeset.get_argument(changeset, :to_agent))

          changeset
          |> Changeset.force_change_attributes(%{
            assignee_id: assignee_id,
            assignee_agent: agent,
            # Assigning to yourself is taking it.
            assignment_state: if(assignee_id == actor_id, do: :accepted, else: :pending),
            assigned_at: DateTime.utc_now(),
            assigned_by_id: actor_id
          })
          |> Changeset.put_context(:assignment_metadata, %{
            "assignee_id" => assignee_id,
            "assignee_agent" => agent,
            "previous_assignee_id" => item.assignee_id
          })

        :error ->
          Changeset.add_error(changeset, field: :to, message: Assignment.refused_message())
      end
    end)
    |> log(:assigned, actor_id, :note)
  end

  defp unassign(changeset, actor_id) do
    changeset
    |> Changeset.before_action(fn changeset ->
      item = changeset.data

      changeset
      |> Changeset.force_change_attributes(%{
        assignee_id: nil,
        assignee_agent: nil,
        assignment_state: nil,
        assigned_at: nil,
        assigned_by_id: nil
      })
      |> Changeset.put_context(:assignment_metadata, %{
        "previous_assignee_id" => item.assignee_id,
        "previous_assignee_agent" => item.assignee_agent
      })
    end)
    |> log(:unassigned, actor_id, :note)
  end

  # B-5423: the requester takes the ticket back. It leaves the triage list and
  # anyone's inbox, and is kept as `deferred`.
  defp withdraw(changeset, actor_id) do
    changeset
    |> Changeset.before_action(fn changeset ->
      item = changeset.data

      changeset
      |> Changeset.force_change_attributes(%{
        status: :deferred,
        needs_triage: false,
        assignee_id: nil,
        assignee_agent: nil,
        assignment_state: nil,
        assigned_at: nil,
        assigned_by_id: nil
      })
      |> Changeset.put_context(:assignment_metadata, %{"previous_assignee_id" => item.assignee_id})
    end)
    |> log(:withdrawn, actor_id, :reason)
  end

  defp accept(changeset, actor_id) do
    changeset
    |> Changeset.force_change_attribute(:assignment_state, :accepted)
    |> maybe_clear_triage()
    |> put_score(:impact)
    |> put_score(:complexity)
    |> Changeset.before_action(&put_parties/1)
    |> log(:accepted, actor_id, nil)
  end

  defp decline(changeset, actor_id) do
    changeset
    |> Changeset.force_change_attribute(:assignment_state, :declined)
    |> Changeset.before_action(&put_parties/1)
    |> log(:declined, actor_id, :reason)
  end

  # A claim by the assignee accepts without triaging: nobody looked at scores.
  defp maybe_clear_triage(changeset) do
    if Changeset.get_argument(changeset, :keep_triage) == true,
      do: changeset,
      else: Changeset.force_change_attribute(changeset, :needs_triage, false)
  end

  defp put_score(changeset, field) do
    case Changeset.get_argument(changeset, field) do
      nil -> changeset
      value -> Changeset.force_change_attribute(changeset, field, value)
    end
  end

  # The other parties of an accept or decline: who assigned it, who asked.
  defp put_parties(changeset) do
    item = changeset.data

    Changeset.put_context(changeset, :assignment_metadata, %{
      "assigned_by_id" => item.assigned_by_id,
      "requester_id" => item.requester_id,
      "assignee_agent" => item.assignee_agent
    })
  end

  defp log(changeset, verb, actor_id, summary_argument) do
    Changeset.after_action(changeset, fn changeset, item ->
      metadata =
        (changeset.context[:assignment_metadata] || %{})
        |> Map.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.put("via", via(changeset))

      attrs = %{
        backlog_item_id: item.id,
        actor_id: actor_id,
        action: verb,
        summary: summary_argument && Changeset.get_argument(changeset, summary_argument),
        metadata: metadata
      }

      with {:ok, _activity} <- BacklogActivity.create(attrs, authorize?: false), do: {:ok, item}
    end)
  end

  # "action" unless the internal assign says otherwise ("ticket_owner").
  defp via(changeset) do
    case changeset.arguments do
      %{via: via} when is_binary(via) -> via
      _ -> "action"
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(value), do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(_), do: nil
end

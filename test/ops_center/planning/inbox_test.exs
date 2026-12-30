defmodule OpsCenter.Planning.InboxTest do
  @moduledoc """
  B-5424: one module answers "what is waiting for this person": questions
  asked of them (B-78) and tickets assigned to them (B-5422). The MCP tool and
  every UI place read it, so the counts cannot disagree.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Inbox

  setup do
    n = System.unique_integer([:positive])
    mission = Factory.create!(:project, %{slug: "inbox-#{n}"})
    other = Factory.create!(:project, %{slug: "inbox-other-#{n}"})
    admin = Factory.create!(:admin, %{email: "owner#{n}@example.org"})
    second = Factory.create!(:admin, %{email: "second#{n}@example.org"})

    member =
      Factory.create!(:user, %{platform_role: :mission_user, email: "member#{n}@example.org"})

    ProjectMembership.add_member!(%{project_id: mission.id, user_id: member.id, role: :member},
      authorize?: false
    )

    make = fn suffix, slugs ->
      {:ok, item} =
        Factory.create_ticket(
          %{number: "B-#{n}#{suffix}", title: "ticket #{suffix}", project_slugs: slugs},
          actor: admin
        )

      item
    end

    %{
      n: n,
      mission: mission,
      other: other,
      admin: admin,
      second: second,
      member: member,
      make: make
    }
  end

  defp ask(item, asker, asked) do
    {:ok, _} =
      BacklogItem.comment_from_page(item, %{comment: "can you check?", ask_user_id: asked.id}, actor: asker)
  end

  defp email(user), do: to_string(user.email)

  test "an empty inbox", %{second: second} do
    assert %{questions: [], assigned: []} = Inbox.waiting(second)
    assert Inbox.counts(second) == %{questions: 0, pending: 0, total: 0}
    assert Inbox.sent(second) == []
  end

  test "questions and assigned tickets are two lists", %{
    make: make,
    mission: mission,
    admin: admin,
    second: second
  } do
    asked = make.(1, [mission.slug])
    assigned = make.(2, [mission.slug])
    ask(asked, admin, second)
    {:ok, _} = BacklogItem.assign(assigned, email(second), %{note: "yours"}, actor: admin)

    assert %{questions: [question], assigned: [ticket]} = Inbox.waiting(second)
    assert question.item_number == asked.number
    assert question.summary == "can you check?"
    assert to_string(question.actor_email) == email(admin)

    assert ticket.number == assigned.number
    assert ticket.assignment_state == :pending
    assert to_string(ticket.requester_email) == email(admin)
    assert ticket.question_waiting == false

    assert Inbox.counts(second) == %{questions: 1, pending: 1, total: 2}
  end

  test "a question on a ticket assigned to the same person shows once, under assigned", %{
    make: make,
    mission: mission,
    admin: admin,
    second: second
  } do
    item = make.(3, [mission.slug])
    ask(item, admin, second)
    {:ok, _} = BacklogItem.assign(item, email(second), %{}, actor: admin)

    assert %{questions: [], assigned: [ticket]} = Inbox.waiting(second)
    assert ticket.question_waiting == true
    assert Inbox.counts(second) == %{questions: 0, pending: 1, total: 1}
  end

  test "an accepted ticket stays listed but is not pending; a declined one leaves", %{
    make: make,
    mission: mission,
    admin: admin,
    second: second
  } do
    accepted = make.(4, [mission.slug])
    declined = make.(5, [mission.slug])
    {:ok, accepted} = BacklogItem.assign(accepted, email(second), %{}, actor: admin)
    {:ok, declined} = BacklogItem.assign(declined, email(second), %{}, actor: admin)
    {:ok, _} = BacklogItem.accept_assignment(accepted, %{}, actor: second)
    {:ok, _} = BacklogItem.decline_assignment(declined, "no", %{}, actor: second)

    assert %{assigned: [ticket]} = Inbox.waiting(second)
    assert ticket.number == accepted.number
    assert Inbox.counts(second) == %{questions: 0, pending: 0, total: 0}

    # The requester sees both under Sent, the declined one with its state.
    sent = Inbox.sent(admin)
    assert Enum.find(sent, &(&1.number == declined.number)).assignment_state == :declined

    assert to_string(Enum.find(sent, &(&1.number == declined.number)).assignee_email) ==
             email(second)
  end

  test "the agent name narrows the assigned list, not the questions", %{
    make: make,
    mission: mission,
    admin: admin,
    second: second
  } do
    for_ops = make.(6, [mission.slug])
    for_codex = make.(7, [mission.slug])
    {:ok, _} = BacklogItem.assign(for_ops, email(second), %{to_agent: "ops_agent"}, actor: admin)
    {:ok, _} = BacklogItem.assign(for_codex, email(second), %{to_agent: "codex"}, actor: admin)

    assert %{assigned: [ticket]} = Inbox.waiting(second, agent: "ops_agent")
    assert ticket.number == for_ops.number
    assert length(Inbox.waiting(second).assigned) == 2
  end

  test "a mission user sees both kinds for tickets they can read only", %{
    make: make,
    mission: mission,
    other: other,
    admin: admin,
    member: member
  } do
    mine = make.(8, [mission.slug])
    theirs = make.(9, [other.slug])
    {:ok, _} = BacklogItem.assign(mine, email(member), %{}, actor: admin)

    # A question row on a ticket of another mission, written past the checks.
    for item <- [mine, theirs] do
      {:ok, _} =
        BacklogActivity.create(
          %{
            backlog_item_id: item.id,
            actor_id: admin.id,
            action: :commented,
            summary: "question on #{item.number}",
            metadata: %{"via" => "page", "asked_user_id" => member.id}
          },
          authorize?: false
        )
    end

    assert %{questions: [], assigned: [ticket]} = Inbox.waiting(member)
    assert ticket.number == mine.number
    assert ticket.question_waiting == true
    assert Inbox.counts(member) == %{questions: 0, pending: 1, total: 1}
  end

  test "no actor, no inbox" do
    assert %{questions: [], assigned: []} = Inbox.waiting(nil)
    assert Inbox.counts(nil) == %{questions: 0, pending: 0, total: 0}
  end
end

defmodule OpsCenter.Planning.BacklogAssignmentTest do
  @moduledoc """
  B-5422: a ticket has a requester (who asked) and an assignee (who is asked to
  do it), separate from claims (who is working on it now). Assignment is
  advisory, the inbox is a query, and every step is on the activity trail.
  """
  use OpsCenter.DataCase, async: true

  alias Ash.Error.Forbidden
  alias OpsCenter.Accounts.User
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogClaim
  alias OpsCenter.Planning.BacklogItem

  setup do
    n = System.unique_integer([:positive])
    mission = Factory.create!(:project, %{slug: "assign-#{n}"})
    other = Factory.create!(:project, %{slug: "assign-other-#{n}"})

    admin = Factory.create!(:admin, %{email: "owner#{n}@example.org"})
    staff = Factory.create!(:user, %{email: "staff#{n}@example.org"})
    second = Factory.create!(:user, %{email: "second#{n}@example.org"})

    member =
      Factory.create!(:user, %{platform_role: :mission_user, email: "member#{n}@example.org"})

    outsider =
      Factory.create!(:user, %{platform_role: :mission_user, email: "outsider#{n}@example.org"})

    ProjectMembership.add_member!(%{project_id: mission.id, user_id: member.id, role: :member},
      authorize?: false
    )

    ProjectMembership.add_member!(%{project_id: other.id, user_id: outsider.id, role: :member},
      authorize?: false
    )

    {:ok, item} =
      Factory.create_ticket(
        %{number: "B-#{n}1", title: "assign me", project_slugs: [mission.slug]},
        actor: admin
      )

    %{
      n: n,
      mission: mission,
      admin: admin,
      staff: staff,
      second: second,
      member: member,
      outsider: outsider,
      item: item
    }
  end

  defp email(user), do: to_string(user.email)

  defp trail(item) do
    {:ok, rows} = BacklogActivity.for_item(item.id, authorize?: false)
    Enum.reverse(rows)
  end

  defp last_activity(item), do: item |> trail() |> List.last()

  defp claim(number, agent, actor) do
    BacklogClaim
    |> Ash.ActionInput.for_action(:claim, %{number: number, agent: agent, host: "laptop"},
      actor: actor,
      authorize?: true
    )
    |> Ash.run_action()
  end

  defp reload(item) do
    {:ok, item} = BacklogItem.by_number(item.number, authorize?: false)
    item
  end

  defp numbers(rows), do: Enum.map(rows, & &1.number)

  describe "requester" do
    test "create stamps the requester from the actor", %{item: item, admin: admin} do
      assert item.requester_id == admin.id
    end

    test "a system write has no requester", %{n: n} do
      {:ok, item} =
        Factory.create_ticket(%{number: "B-#{n}2", title: "t"}, authorize?: false)

      assert item.requester_id == nil
    end

    test "a new ticket is unassigned and not waiting for triage", %{item: item} do
      assert item.assignee_id == nil
      assert item.assignment_state == nil
      assert item.needs_triage == false
    end
  end

  describe "assign" do
    test "sets the assignee as pending and records both parties", %{
      item: item,
      admin: admin,
      staff: staff
    } do
      assert {:ok, assigned} =
               BacklogItem.assign(item, email(staff), %{note: "please look"}, actor: admin)

      assert assigned.assignee_id == staff.id
      assert assigned.assignee_agent == nil
      assert assigned.assignment_state == :pending
      assert assigned.assigned_by_id == admin.id
      assert %DateTime{} = assigned.assigned_at

      row = last_activity(item)
      assert row.action == :assigned
      assert row.actor_id == admin.id
      assert row.summary == "please look"
      assert row.metadata["assignee_id"] == staff.id
      assert row.metadata["via"] == "action"
      refute inspect(row.metadata) =~ "example.org"
    end

    test "the e-mail address is matched without regard to case", %{
      item: item,
      admin: admin,
      staff: staff
    } do
      assert {:ok, assigned} =
               BacklogItem.assign(item, String.upcase(email(staff)), %{}, actor: admin)

      assert assigned.assignee_id == staff.id
    end

    test "can name an agent of that user", %{item: item, admin: admin, staff: staff} do
      assert {:ok, assigned} =
               BacklogItem.assign(item, email(staff), %{to_agent: "ops_agent"}, actor: admin)

      assert assigned.assignee_agent == "ops_agent"
      assert last_activity(item).metadata["assignee_agent"] == "ops_agent"
    end

    test "to `me` assigns the caller and is accepted at once", %{item: item, admin: admin} do
      assert {:ok, assigned} = BacklogItem.assign(item, "me", %{}, actor: admin)
      assert assigned.assignee_id == admin.id
      assert assigned.assignment_state == :accepted
    end

    test "a note that looks like a secret is refused", %{item: item, admin: admin, staff: staff} do
      assert {:error, _} =
               BacklogItem.assign(item, email(staff), %{note: "api_token=sk-live-abc123"}, actor: admin)

      assert reload(item).assignee_id == nil
    end

    test "is refused with one plain message for an unknown, inactive or unreadable assignee", %{
      item: item,
      admin: admin,
      staff: staff,
      outsider: outsider
    } do
      staff
      |> Ash.Changeset.for_update(:deactivate, %{}, authorize?: false)
      |> Ash.update!()

      messages =
        for to <- ["nobody@example.org", email(staff), email(outsider)] do
          assert {:error, error} = BacklogItem.assign(item, to, %{}, actor: admin)
          refute match?(%Forbidden{}, error)
          Exception.message(error)
        end

      assert Enum.all?(messages, &(&1 =~ "can't be assigned"))
      # One message for all three, so it cannot be used to test addresses.
      assert messages |> Enum.map(&String.replace(&1, ~r/\s+/, " ")) |> Enum.uniq() |> length() ==
               1

      assert reload(item).assignee_id == nil
    end

    test "a mission member who can read the ticket can be the assignee", %{
      item: item,
      admin: admin,
      member: member
    } do
      assert {:ok, assigned} = BacklogItem.assign(item, email(member), %{}, actor: admin)
      assert assigned.assignee_id == member.id
    end
  end

  describe "who may assign and unassign" do
    test "a platform user who is neither requester nor assignee may not", %{
      item: item,
      staff: staff,
      second: second
    } do
      assert {:error, %Forbidden{}} = BacklogItem.assign(item, email(second), %{}, actor: staff)
      assert {:error, %Forbidden{}} = BacklogItem.assign(item, "me", %{}, actor: staff)
      assert {:error, %Forbidden{}} = BacklogItem.unassign(item, %{}, actor: staff)
    end

    test "the requester may assign and unassign their own ticket", %{
      n: n,
      mission: mission,
      staff: staff,
      second: second
    } do
      {:ok, item} =
        Factory.create_ticket(
          %{number: "B-#{n}3", title: "mine", project_slugs: [mission.slug]},
          authorize?: false
        )

      # Stand in for B-5423's :submit: a ticket requested by a non-admin.
      item = item |> Ecto.Changeset.change(requester_id: staff.id) |> OpsCenter.Repo.update!()

      assert {:ok, assigned} = BacklogItem.assign(item, email(second), %{}, actor: staff)
      assert assigned.assignee_id == second.id
      assert {:ok, cleared} = BacklogItem.unassign(assigned, %{}, actor: staff)
      assert cleared.assignee_id == nil
    end

    test "the current assignee may hand the ticket on", %{
      item: item,
      admin: admin,
      staff: staff,
      second: second
    } do
      {:ok, item} = BacklogItem.assign(item, email(staff), %{}, actor: admin)

      assert {:ok, handed} =
               BacklogItem.assign(item, email(second), %{note: "better with you"}, actor: staff)

      assert handed.assignee_id == second.id
      assert handed.assignment_state == :pending
      assert handed.assigned_by_id == staff.id

      row = last_activity(item)
      assert row.action == :assigned
      assert row.actor_id == staff.id
      assert row.metadata["assignee_id"] == second.id
      assert row.metadata["previous_assignee_id"] == staff.id

      # The former assignee is no longer a party.
      assert {:error, %Forbidden{}} = BacklogItem.unassign(handed, %{}, actor: staff)
    end

    test "the plain update, ship and comment stay admin only", %{
      item: item,
      admin: admin,
      staff: staff
    } do
      {:ok, item} = BacklogItem.assign(item, email(staff), %{}, actor: admin)

      assert {:error, %Forbidden{}} = BacklogItem.update(item, %{title: "x"}, actor: staff)
      assert {:error, %Forbidden{}} = BacklogItem.ship(item, %{summary: "x"}, actor: staff)
      assert {:error, %Forbidden{}} = BacklogItem.comment(item, %{summary: "x"}, actor: staff)
    end

    test "the assignment fields cannot be written through update", %{
      item: item,
      admin: admin,
      staff: staff
    } do
      assert {:error, _} = BacklogItem.update(item, %{assignee_id: staff.id}, actor: admin)
      assert {:error, _} = BacklogItem.update(item, %{requester_id: staff.id}, actor: admin)
      assert {:error, _} = BacklogItem.update(item, %{needs_triage: true}, actor: admin)
    end
  end

  describe "unassign" do
    test "clears the assignment and records who was on it", %{
      item: item,
      admin: admin,
      staff: staff
    } do
      {:ok, item} = BacklogItem.assign(item, email(staff), %{to_agent: "codex"}, actor: admin)
      assert {:ok, cleared} = BacklogItem.unassign(item, %{note: "not needed"}, actor: admin)

      assert cleared.assignee_id == nil
      assert cleared.assignee_agent == nil
      assert cleared.assignment_state == nil
      assert cleared.assigned_at == nil
      assert cleared.assigned_by_id == nil

      row = last_activity(item)
      assert row.action == :unassigned
      assert row.summary == "not needed"
      assert row.metadata["previous_assignee_id"] == staff.id
    end
  end

  describe "accept and decline" do
    setup %{item: item, admin: admin, staff: staff} do
      {:ok, item} = BacklogItem.assign(item, email(staff), %{}, actor: admin)
      %{item: item}
    end

    test "only the assignee may accept or decline", %{item: item, admin: admin, second: second} do
      for actor <- [admin, second] do
        assert {:error, %Forbidden{}} = BacklogItem.accept_assignment(item, %{}, actor: actor)

        assert {:error, %Forbidden{}} =
                 BacklogItem.decline_assignment(item, "not mine", %{}, actor: actor)
      end

      assert reload(item).assignment_state == :pending
    end

    test "accept records it and can triage in the same call", %{
      item: item,
      admin: admin,
      staff: staff
    } do
      item = item |> Ecto.Changeset.change(needs_triage: true) |> OpsCenter.Repo.update!()

      assert {:ok, accepted} =
               BacklogItem.accept_assignment(item, %{impact: 4, complexity: 2}, actor: staff)

      assert accepted.assignment_state == :accepted
      assert accepted.needs_triage == false
      assert accepted.impact == 4
      assert accepted.complexity == 2

      row = last_activity(item)
      assert row.action == :accepted
      assert row.actor_id == staff.id
      assert row.metadata["assigned_by_id"] == admin.id
    end

    test "decline needs a reason, keeps it on the trail, and names both parties", %{
      item: item,
      admin: admin,
      staff: staff
    } do
      assert {:error, _} = BacklogItem.decline_assignment(item, "", %{}, actor: staff)
      assert {:error, _} = BacklogItem.decline_assignment(item, "   ", %{}, actor: staff)

      assert {:ok, declined} =
               BacklogItem.decline_assignment(item, "no time this month", %{}, actor: staff)

      assert declined.assignment_state == :declined
      assert declined.assignee_id == staff.id

      row = last_activity(item)
      assert row.action == :declined
      assert row.actor_id == staff.id
      assert row.summary == "no time this month"
      assert row.metadata["assigned_by_id"] == admin.id
    end
  end

  describe "the whole path is on the trail" do
    test "assign, hand on, decline, unassign", %{
      item: item,
      admin: admin,
      staff: staff,
      second: second
    } do
      {:ok, item} = BacklogItem.assign(item, email(staff), %{}, actor: admin)
      {:ok, item} = BacklogItem.assign(item, email(second), %{}, actor: staff)
      {:ok, item} = BacklogItem.decline_assignment(item, "wrong person", %{}, actor: second)
      {:ok, item} = BacklogItem.unassign(item, %{}, actor: admin)

      assert item |> trail() |> Enum.map(& &1.action) ==
               [:filed, :assigned, :assigned, :declined, :unassigned]

      {:ok, rows} = BacklogActivity.for_number(item.number, %{action: :declined}, actor: admin)
      assert [%{summary: "wrong person"}] = rows
    end
  end

  describe "inbox" do
    setup %{n: n, mission: mission, admin: admin, staff: staff, second: second} do
      make = fn suffix, attrs ->
        {:ok, item} =
          Factory.create_ticket(
            Map.merge(
              %{
                number: "B-#{n}#{suffix}",
                title: "inbox #{suffix}",
                project_slugs: [mission.slug]
              },
              attrs
            ),
            actor: admin
          )

        item
      end

      plain = make.(10, %{})
      for_ops = make.(11, %{})
      for_codex = make.(12, %{})
      declined = make.(13, %{})
      shipped = make.(14, %{})
      superseded = make.(15, %{})
      elsewhere = make.(16, %{})
      _unassigned = make.(17, %{})

      {:ok, plain} = BacklogItem.assign(plain, email(staff), %{}, actor: admin)

      {:ok, for_ops} =
        BacklogItem.assign(for_ops, email(staff), %{to_agent: "ops_agent"}, actor: admin)

      {:ok, for_codex} =
        BacklogItem.assign(for_codex, email(staff), %{to_agent: "codex"}, actor: admin)

      {:ok, declined} = BacklogItem.assign(declined, email(staff), %{}, actor: admin)
      {:ok, _} = BacklogItem.decline_assignment(declined, "no", %{}, actor: staff)
      {:ok, shipped} = BacklogItem.assign(shipped, email(staff), %{}, actor: admin)
      {:ok, _} = BacklogItem.ship(shipped, %{summary: "done"}, actor: admin)
      {:ok, superseded} = BacklogItem.assign(superseded, email(staff), %{}, actor: admin)
      {:ok, _} = BacklogItem.supersede(superseded, %{superseded_by: plain.number}, actor: admin)
      {:ok, _} = BacklogItem.assign(elsewhere, email(second), %{}, actor: admin)

      %{plain: plain, for_ops: for_ops, for_codex: for_codex, declined: declined}
    end

    test "returns only the caller's open, not declined tickets, newest assignment first", %{
      staff: staff,
      plain: plain,
      for_ops: for_ops,
      for_codex: for_codex
    } do
      {:ok, rows} = BacklogItem.inbox(%{}, actor: staff)
      assert numbers(rows) == [for_codex.number, for_ops.number, plain.number]
    end

    test "with an agent name: that agent's tickets plus those with no agent", %{
      staff: staff,
      plain: plain,
      for_ops: for_ops
    } do
      {:ok, rows} = BacklogItem.inbox(%{agent: "ops_agent"}, actor: staff)
      assert numbers(rows) == [for_ops.number, plain.number]
    end

    test "narrows by state and by mission", %{staff: staff, mission: mission, plain: plain} do
      {:ok, _} = BacklogItem.accept_assignment(plain, %{}, actor: staff)

      {:ok, rows} = BacklogItem.inbox(%{state: :accepted}, actor: staff)
      assert numbers(rows) == [plain.number]

      {:ok, rows} = BacklogItem.inbox(%{state: :pending}, actor: staff)
      refute plain.number in numbers(rows)
      assert length(rows) == 2

      {:ok, rows} = BacklogItem.inbox(%{project: mission.slug}, actor: staff)
      assert length(rows) == 3

      {:ok, rows} = BacklogItem.inbox(%{project: "no-such-mission"}, actor: staff)
      assert rows == []
    end

    test "someone else's inbox is their own", %{second: second, admin: admin} do
      {:ok, rows} = BacklogItem.inbox(%{}, actor: second)
      assert length(rows) == 1

      {:ok, rows} = BacklogItem.inbox(%{}, actor: admin)
      assert rows == []
    end

    test "sent lists the caller's open requests with assignee and state", %{
      admin: admin,
      staff: staff,
      declined: declined,
      plain: plain
    } do
      {:ok, rows} = BacklogItem.sent(%{}, actor: admin)

      # Everything the admin filed that is still open, declined ones included.
      assert declined.number in numbers(rows)
      assert plain.number in numbers(rows)
      assert Enum.all?(rows, &(&1.status not in [:shipped, :superseded]))

      row = Enum.find(rows, &(&1.number == declined.number))
      assert row.assignment_state == :declined
      assert row.assignee_id == staff.id

      {:ok, rows} = BacklogItem.sent(%{}, actor: staff)
      assert rows == []
    end
  end

  describe "claims" do
    setup %{item: item, admin: admin, staff: staff} do
      {:ok, item} = BacklogItem.assign(item, email(staff), %{}, actor: admin)
      %{item: item}
    end

    test "a claim by the assignee accepts the assignment", %{item: item, staff: staff} do
      assert {:ok, result} = claim(item.number, "claude_code", staff)
      assert result["status"] == "ok"
      assert result["forked"] == false
      assert result["assignment_accepted"] == true

      assert reload(item).assignment_state == :accepted
      assert last_activity(item).action == :accepted
    end

    test "a claim by someone else is not refused and accepts nothing", %{
      item: item,
      second: second,
      staff: staff
    } do
      assert {:ok, first} = claim(item.number, "codex", second)
      assert first["status"] == "ok"
      refute Map.has_key?(first, "assignment_accepted")
      assert reload(item).assignment_state == :pending

      # And the assignee claiming afterwards is reported as a fork, as before.
      assert {:ok, result} = claim(item.number, "claude_code", staff)
      assert result["forked"] == true
      assert length(result["other_claimants"]) == 1
    end

    test "an assignment to a named agent is accepted only by that agent's claim", %{
      item: item,
      admin: admin,
      staff: staff
    } do
      {:ok, item} = BacklogItem.assign(item, email(staff), %{to_agent: "ops_agent"}, actor: admin)

      assert {:ok, result} = claim(item.number, "codex", staff)
      refute Map.has_key?(result, "assignment_accepted")
      assert reload(item).assignment_state == :pending

      assert {:ok, result} = claim(item.number, "ops_agent", staff)
      assert result["assignment_accepted"] == true
      assert reload(item).assignment_state == :accepted
    end

    test "renewing a claim does not write a second accepted row", %{item: item, staff: staff} do
      {:ok, _} = claim(item.number, "claude_code", staff)
      {:ok, result} = claim(item.number, "claude_code", staff)
      refute Map.has_key?(result, "assignment_accepted")

      assert item |> trail() |> Enum.count(&(&1.action == :accepted)) == 1
    end
  end

  test "the activity verbs exist" do
    for verb <- [:assigned, :unassigned, :accepted, :declined] do
      assert verb in BacklogActivity.actions()
    end
  end

  test "the user fixture has the role the test names", %{member: member} do
    assert %User{platform_role: :mission_user} = member
  end
end

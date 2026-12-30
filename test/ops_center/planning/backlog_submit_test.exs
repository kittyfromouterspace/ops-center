defmodule OpsCenter.Planning.BacklogSubmitTest do
  @moduledoc """
  B-5423: a member of a mission can send a ticket to it. The server sets
  everything but title, body, mission and assignee; the mission's ticket owner
  is the default assignee; a ticket with no assignee waits for triage.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.TicketOwner

  setup do
    n = System.unique_integer([:positive])
    mission = Factory.create!(:project, %{slug: "submit-#{n}"})
    other = Factory.create!(:project, %{slug: "submit-other-#{n}"})

    admin = Factory.create!(:admin, %{email: "owner#{n}@example.org"})
    staff = Factory.create!(:user, %{email: "staff#{n}@example.org"})

    member =
      Factory.create!(:user, %{platform_role: :mission_user, email: "member#{n}@example.org"})

    viewer =
      Factory.create!(:user, %{platform_role: :mission_user, email: "viewer#{n}@example.org"})

    for {user, role} <- [{member, :member}, {viewer, :viewer}] do
      ProjectMembership.add_member!(%{project_id: mission.id, user_id: user.id, role: role},
        authorize?: false
      )
    end

    %{
      n: n,
      mission: mission,
      other: other,
      admin: admin,
      staff: staff,
      member: member,
      viewer: viewer
    }
  end

  defp email(user), do: to_string(user.email)

  defp submit(attrs, actor), do: BacklogItem.submit(attrs, actor: actor)

  defp verbs(item) do
    {:ok, rows} = BacklogActivity.for_item(item.id, authorize?: false)
    rows |> Enum.reverse() |> Enum.map(& &1.action)
  end

  defp last_activity(item) do
    {:ok, [row | _]} = BacklogActivity.for_item(item.id, authorize?: false)
    row
  end

  describe "who may submit" do
    test "a member submits to their mission and sees it under Sent", %{
      mission: mission,
      member: member
    } do
      assert {:ok, item} =
               submit(
                 %{title: "The export is broken", body: "since Monday", project: mission.slug},
                 member
               )

      assert item.number =~ ~r/^B-\d+$/
      assert item.requester_id == member.id
      assert item.needs_triage == true
      assert item.status == :open
      assert item.impact == 3
      assert item.complexity == 3
      assert item.family == nil

      {:ok, loaded} = BacklogItem.by_number(item.number, authorize?: false, load: [:projects])
      assert Enum.map(loaded.projects, & &1.slug) == [mission.slug]

      {:ok, sent} = BacklogItem.sent(%{}, actor: member)
      assert Enum.map(sent, & &1.number) == [item.number]
      assert :filed in verbs(item)
    end

    test "a viewer cannot submit", %{mission: mission, viewer: viewer} do
      assert {:error, %Forbidden{}} = submit(%{title: "t", project: mission.slug}, viewer)
    end

    test "nobody can submit to a mission they are not in", %{
      other: other,
      member: member,
      staff: staff
    } do
      assert {:error, %Forbidden{}} = submit(%{title: "t", project: other.slug}, member)
      # A platform user in member scope (the default) needs the membership too.
      assert {:error, %Forbidden{}} = submit(%{title: "t", project: other.slug}, staff)
      assert {:error, %Forbidden{}} = submit(%{title: "t", project: "no-such-mission"}, member)
    end

    test "an admin can submit to any mission; an unknown one is a plain error", %{
      other: other,
      admin: admin
    } do
      assert {:ok, item} = submit(%{title: "t", project: other.slug}, admin)
      assert item.requester_id == admin.id

      assert {:error, error} = submit(%{title: "t", project: "no-such-mission"}, admin)
      refute match?(%Forbidden{}, error)
      assert Exception.message(error) =~ "No mission"
    end

    test "a mission is required", %{member: member} do
      assert {:error, error} = submit(%{title: "t"}, member)
      refute match?(%Forbidden{}, error)
    end

    test "the plain create stays admin only", %{member: member, staff: staff} do
      assert {:error, %Forbidden{}} =
               Factory.create_ticket(%{title: "t"}, actor: member)

      assert {:error, %Forbidden{}} = Factory.create_ticket(%{title: "t"}, actor: staff)
    end
  end

  describe "what the caller cannot set" do
    test "scores, status, family, repo and number are refused", %{
      mission: mission,
      member: member
    } do
      for extra <- [
            %{impact: 5},
            %{complexity: 1},
            %{status: :shipped},
            %{family: "mine"},
            %{repo: "other"},
            %{number: "B-1"},
            %{needs_triage: false},
            %{requester_id: Ash.UUID.generate()}
          ] do
        assert {:error, error} =
                 submit(Map.merge(%{title: "t", project: mission.slug}, extra), member)

        refute match?(%Forbidden{}, error)
      end
    end

    test "a body that looks like a secret is refused", %{mission: mission, member: member} do
      assert {:error, _} =
               submit(
                 %{title: "t", body: "api_token=sk-live-abc123", project: mission.slug},
                 member
               )
    end
  end

  describe "assignee" do
    test "with no ticket owner the ticket is unassigned and needs triage", %{
      mission: mission,
      member: member
    } do
      {:ok, item} = submit(%{title: "t", project: mission.slug}, member)
      assert item.assignee_id == nil
      assert item.assignment_state == nil
      assert item.needs_triage == true
      assert verbs(item) == [:filed]
    end

    test "the mission's ticket owner is the default assignee", %{
      mission: mission,
      admin: admin,
      staff: staff,
      member: member
    } do
      assert {:ok, _} = TicketOwner.set(mission.slug, email(staff), admin)

      {:ok, item} = submit(%{title: "t", project: mission.slug}, member)
      assert item.assignee_id == staff.id
      assert item.assignment_state == :pending
      assert item.assigned_by_id == member.id
      assert verbs(item) == [:filed, :assigned]
      assert last_activity(item).metadata["via"] == "ticket_owner"

      {:ok, inbox} = BacklogItem.inbox(%{}, actor: staff)
      assert Enum.map(inbox, & &1.number) == [item.number]
    end

    test "an explicit assignee wins over the ticket owner", %{
      mission: mission,
      admin: admin,
      staff: staff,
      member: member
    } do
      {:ok, _} = TicketOwner.set(mission.slug, email(staff), admin)

      {:ok, item} =
        submit(
          %{title: "t", project: mission.slug, to: email(admin), to_agent: "ops_agent"},
          member
        )

      assert item.assignee_id == admin.id
      assert item.assignee_agent == "ops_agent"
      assert last_activity(item).metadata["via"] == "action"
    end

    test "an assignee who cannot be assigned refuses the whole submit", %{
      mission: mission,
      member: member
    } do
      before = BacklogItem.sent!(%{}, actor: member)

      assert {:error, error} =
               submit(%{title: "t", project: mission.slug, to: "nobody@example.org"}, member)

      assert Exception.message(error) =~ "can't be assigned"
      assert BacklogItem.sent!(%{}, actor: member) == before
    end

    test "a ticket owner who was deactivated is skipped", %{
      mission: mission,
      admin: admin,
      staff: staff,
      member: member
    } do
      {:ok, _} = TicketOwner.set(mission.slug, email(staff), admin)
      staff |> Ash.Changeset.for_update(:deactivate, %{}, actor: admin) |> Ash.update!()

      {:ok, item} = submit(%{title: "t", project: mission.slug}, member)
      assert item.assignee_id == nil
      assert item.needs_triage == true
    end
  end

  describe "the ticket owner setting" do
    test "only an admin sets it, and only to an active staff user", %{
      mission: mission,
      admin: admin,
      staff: staff,
      member: member
    } do
      assert {:error, _} = TicketOwner.set(mission.slug, email(staff), member)
      assert {:error, _} = TicketOwner.set(mission.slug, email(staff), staff)
      assert {:error, _} = TicketOwner.set(mission.slug, email(member), admin)
      assert {:error, _} = TicketOwner.set(mission.slug, "nobody@example.org", admin)
      assert {:error, _} = TicketOwner.set("no-such-mission", email(staff), admin)

      assert {:ok, project} = TicketOwner.set(mission.slug, email(staff), admin)
      assert project.ticket_owner_id == staff.id

      # Not in config: config keys are exported to the mission's VM.
      assert Project.by_slug!(mission.slug, authorize?: false).config == mission.config

      assert {:ok, cleared} = TicketOwner.set(mission.slug, nil, admin)
      assert cleared.ticket_owner_id == nil
    end

    test "a mission owner cannot set it through the project update", %{
      mission: mission,
      member: member
    } do
      ProjectMembership
      |> Ash.Query.for_read(:read)
      |> Ash.read!(authorize?: false)
      |> Enum.find(&(&1.user_id == member.id))
      |> ProjectMembership.update_role!(:owner, authorize?: false)

      assert {:error, _} =
               mission
               |> Ash.Changeset.for_update(:set_ticket_owner, %{ticket_owner_id: member.id}, actor: member)
               |> Ash.update()
    end
  end

  describe "rate limit" do
    setup do
      Application.put_env(:ops_center, :ticket_submit_limit, 2)
      on_exit(fn -> Application.delete_env(:ops_center, :ticket_submit_limit) end)
    end

    test "is per user and answers with a plain message", %{
      mission: mission,
      member: member,
      admin: admin
    } do
      assert {:ok, _} = submit(%{title: "one", project: mission.slug}, member)
      assert {:ok, _} = submit(%{title: "two", project: mission.slug}, member)

      assert {:error, error} = submit(%{title: "three", project: mission.slug}, member)
      refute match?(%Forbidden{}, error)
      assert Exception.message(error) =~ "You have sent 2 tickets in the last hour"

      assert length(BacklogItem.sent!(%{}, actor: member)) == 2

      # Someone else is not affected.
      assert {:ok, _} = submit(%{title: "other", project: mission.slug}, admin)
    end
  end

  describe "the requester's own ticket" do
    setup %{mission: mission, member: member} do
      {:ok, item} = submit(%{title: "mine", project: mission.slug}, member)
      %{item: item}
    end

    test "the requester may comment; another member may not", %{
      item: item,
      member: member,
      viewer: viewer,
      staff: staff
    } do
      assert {:ok, _} = BacklogItem.comment(item, %{summary: "one more detail"}, actor: member)
      assert last_activity(item).summary == "one more detail"
      assert last_activity(item).actor_id == member.id

      assert {:error, %Forbidden{}} = BacklogItem.comment(item, %{summary: "x"}, actor: viewer)
      assert {:error, %Forbidden{}} = BacklogItem.comment(item, %{summary: "x"}, actor: staff)
    end

    test "the requester may not edit, ship or triage it", %{item: item, member: member} do
      assert {:error, %Forbidden{}} = BacklogItem.update(item, %{title: "x"}, actor: member)
      assert {:error, %Forbidden{}} = BacklogItem.ship(item, %{summary: "x"}, actor: member)
      assert {:error, %Forbidden{}} = BacklogItem.triage(item, %{impact: 5}, actor: member)
    end

    test "the requester may withdraw it while it waits for triage", %{item: item, member: member} do
      assert {:ok, withdrawn} =
               BacklogItem.withdraw(item, %{reason: "solved itself"}, actor: member)

      assert withdrawn.status == :deferred
      assert withdrawn.needs_triage == false
      assert withdrawn.assignee_id == nil

      row = last_activity(item)
      assert row.action == :withdrawn
      assert row.summary == "solved itself"
      assert row.actor_id == member.id
    end

    test "nobody else may withdraw it", %{item: item, admin: admin, viewer: viewer} do
      assert {:error, %Forbidden{}} = BacklogItem.withdraw(item, %{}, actor: admin)
      assert {:error, %Forbidden{}} = BacklogItem.withdraw(item, %{}, actor: viewer)
    end

    test "after triage it can no longer be withdrawn", %{item: item, admin: admin, member: member} do
      assert {:ok, triaged} = BacklogItem.triage(item, %{impact: 4, complexity: 2}, actor: admin)
      assert triaged.needs_triage == false
      assert triaged.impact == 4
      assert triaged.complexity == 2

      assert {:error, error} = BacklogItem.withdraw(triaged, %{}, actor: member)
      refute match?(%Forbidden{}, error)
      assert Exception.message(error) =~ "can no longer be withdrawn"
    end
  end

  describe "read scope for requested and assigned tickets" do
    test "a mission user reads a ticket they requested after losing the membership", %{
      mission: mission,
      member: member
    } do
      {:ok, item} = submit(%{title: "mine", project: mission.slug}, member)

      ProjectMembership
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&(&1.user_id == member.id))
      |> Enum.each(&ProjectMembership.remove_member!(&1, authorize?: false))

      assert {:ok, _} = BacklogItem.by_number(item.number, actor: member)
      assert {:ok, [_ | _]} = BacklogActivity.for_number(item.number, actor: member)
      assert [_] = BacklogItem.sent!(%{}, actor: member)
    end

    test "a mission user reads a ticket assigned to them, and not its neighbours", %{
      n: n,
      other: other,
      admin: admin,
      member: member
    } do
      {:ok, theirs} =
        Factory.create_ticket(
          %{number: "B-#{n}7", title: "t", project_slugs: [other.slug]},
          actor: admin
        )

      {:ok, hidden} =
        Factory.create_ticket(
          %{number: "B-#{n}8", title: "t", project_slugs: [other.slug]},
          actor: admin
        )

      assert {:error, _} = BacklogItem.by_number(theirs.number, actor: member)

      # Assigned directly in the database: assign refuses someone who cannot
      # read the ticket, but a membership can end after the assignment.
      theirs
      |> Ecto.Changeset.change(assignee_id: member.id, assignment_state: :pending)
      |> OpsCenter.Repo.update!()

      assert {:ok, _} = BacklogItem.by_number(theirs.number, actor: member)
      assert {:ok, [_ | _]} = BacklogActivity.for_number(theirs.number, actor: member)
      assert {:error, _} = BacklogItem.by_number(hidden.number, actor: member)
    end
  end
end

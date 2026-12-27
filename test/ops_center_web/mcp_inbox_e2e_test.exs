defmodule OpsCenterWeb.McpInboxE2ETest do
  @moduledoc """
  B-5424 through the real MCP server: send, assign, accept, decline, hand on
  and read an inbox, with the refused cases, for an admin key, a platform
  user's key and a mission user's key.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.Accounts.ApiKey
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogClaim
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.TicketOwner

  setup do
    admin = Factory.create!(:admin, %{email: "owner@example.org"})
    staff = Factory.create!(:user, %{email: "staff@example.org"})
    member = Factory.create!(:user, %{platform_role: :mission_user, email: "member@example.org"})
    viewer = Factory.create!(:user, %{platform_role: :mission_user, email: "viewer@example.org"})

    stranger =
      Factory.create!(:user, %{platform_role: :mission_user, email: "stranger@example.org"})

    mine = Factory.create!(:project, %{slug: "inbox-mine"})
    other = Factory.create!(:project, %{slug: "inbox-other"})

    for {user, project, role} <- [
          {member, mine, :member},
          {viewer, mine, :viewer},
          {staff, mine, :admin},
          {stranger, other, :member}
        ] do
      ProjectMembership.add_member!(%{project_id: project.id, user_id: user.id, role: role},
        authorize?: false
      )
    end

    {:ok, _} =
      Factory.create_ticket(
        %{number: "B-7001", title: "mine one", project_slugs: [mine.slug]},
        actor: admin
      )

    {:ok, _} =
      Factory.create_ticket(
        %{number: "B-7002", title: "other one", project_slugs: [other.slug]},
        actor: admin
      )

    # staff claimed as ops_agent recently: the agent name list_assignees shows.
    {:ok, _} =
      BacklogClaim
      |> Ash.ActionInput.for_action(
        :claim,
        %{number: "B-7001", agent: "ops_agent", host: "server4"},
        actor: staff
      )
      |> Ash.run_action()

    key = fn user ->
      {:ok, key} = ApiKey.create(user.id, %{label: "test"}, actor: admin)
      key.__metadata__.plaintext_api_key
    end

    %{
      admin: admin,
      staff: staff,
      member: member,
      admin_key: key.(admin),
      staff_key: key.(staff),
      member_key: key.(member),
      viewer_key: key.(viewer),
      stranger_key: key.(stranger)
    }
  end

  defp rpc(conn, key, method, params) do
    body = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer #{key}")
    |> post("/mcp", body)
  end

  defp call(conn, key, tool, args), do: rpc(conn, key, "tools/call", %{"name" => tool, "arguments" => args})

  defp text(conn) do
    conn.resp_body
    |> Jason.decode!()
    |> get_in(["result", "content"])
    |> List.wrap()
    |> Enum.map_join(& &1["text"])
  end

  defp error?(conn) do
    payload = Jason.decode!(conn.resp_body)
    get_in(payload, ["result", "isError"]) == true or Map.has_key?(payload, "error")
  end

  defp ok(conn) do
    refute error?(conn), "MCP tool returned an error: #{conn.resp_body}"
    conn |> text() |> Jason.decode!()
  end

  defp refused(conn) do
    assert error?(conn), "expected a refusal, got: #{conn.resp_body}"
    conn.resp_body
  end

  defp numbers(page), do: Enum.map(page["rows"], & &1["number"])

  test "a mission member sends a ticket, the ticket owner finds it, accepts and it shows as sent",
       ctx do
    %{conn: conn, admin: admin, member_key: member_key, admin_key: admin_key} = ctx
    {:ok, _} = TicketOwner.set("inbox-mine", "owner@example.org", admin)

    sent =
      conn
      |> call(member_key, "send_ticket", %{
        "input" => %{
          "title" => "The export is broken",
          "body" => "since Monday",
          "project" => "inbox-mine"
        }
      })
      |> ok()

    assert sent["number"] =~ ~r/^B-\d+$/
    assert sent["requester"] == "member@example.org"
    assert sent["assignee"] == "owner@example.org"
    assert sent["assignment_state"] == "pending"
    assert sent["needs_triage"] == true
    refute Map.has_key?(sent, "body")

    inbox = conn |> call(admin_key, "my_inbox", %{"input" => %{}}) |> ok()
    assert numbers(inbox) == [sent["number"]]
    assert inbox["total"] == 1
    assert inbox["counts"] == %{"questions" => 0, "pending" => 1, "total" => 1}
    assert inbox["questions"] == []
    assert hd(inbox["rows"])["requester"] == "member@example.org"

    accepted =
      conn
      |> call(admin_key, "accept_assignment", %{
        "input" => %{"number" => sent["number"], "impact" => 4, "complexity" => 2}
      })
      |> ok()

    assert accepted["assignment_state"] == "accepted"
    assert accepted["needs_triage"] == false
    assert accepted["impact"] == 4

    mine = conn |> call(member_key, "my_sent", %{"input" => %{}}) |> ok()
    assert numbers(mine) == [sent["number"]]
    assert hd(mine["rows"])["assignment_state"] == "accepted"
    assert hd(mine["rows"])["assignee"] == "owner@example.org"

    inbox = conn |> call(admin_key, "my_inbox", %{"input" => %{"state" => "pending"}}) |> ok()
    assert inbox["rows"] == []
  end

  test "send_ticket is refused for a viewer, another mission and server-set fields", ctx do
    %{conn: conn, member_key: member_key, viewer_key: viewer_key} = ctx

    conn
    |> call(viewer_key, "send_ticket", %{"input" => %{"title" => "t", "project" => "inbox-mine"}})
    |> refused()

    conn
    |> call(member_key, "send_ticket", %{"input" => %{"title" => "t", "project" => "inbox-other"}})
    |> refused()

    conn |> call(member_key, "send_ticket", %{"input" => %{"title" => "t"}}) |> refused()

    conn
    |> call(member_key, "send_ticket", %{
      "input" => %{"title" => "t", "project" => "inbox-mine", "to" => "stranger@example.org"}
    })
    |> refused()

    {:ok, before} = BacklogItem.list(authorize?: false)

    call(conn, member_key, "send_ticket", %{
      "input" => %{
        "title" => "sneaky",
        "project" => "inbox-mine",
        "impact" => 5,
        "status" => "shipped"
      }
    })

    {:ok, items} = BacklogItem.list(authorize?: false)

    case Enum.find(items, &(&1.title == "sneaky")) do
      nil -> assert length(items) == length(before)
      item -> assert {item.impact, item.status} == {3, :open}
    end
  end

  test "tools/list shows send_ticket and my_inbox to a mission user", %{
    conn: conn,
    member_key: member_key
  } do
    names =
      conn
      |> rpc(member_key, "tools/list", %{})
      |> Map.fetch!(:resp_body)
      |> Jason.decode!()
      |> get_in(["result", "tools"])
      |> Enum.map(& &1["name"])

    for tool <-
          ~w(send_ticket my_inbox my_sent list_assignees accept_assignment decline_assignment) do
      assert tool in names, "#{tool} is not listed for a mission user"
    end
  end

  test "assign, hand on, decline and unassign, with the refused cases", ctx do
    %{conn: conn, admin_key: admin_key, staff_key: staff_key, member_key: member_key} = ctx

    # Not the requester, not the assignee: refused.
    conn
    |> call(staff_key, "assign_backlog_item", %{"input" => %{"number" => "B-7001", "to" => "me"}})
    |> refused()

    assigned =
      conn
      |> call(admin_key, "assign_backlog_item", %{
        "input" => %{
          "number" => "B-7001",
          "to" => "staff@example.org",
          "to_agent" => "ops_agent",
          "note" => "yours"
        }
      })
      |> ok()

    assert assigned["assignee"] == "staff@example.org"
    assert assigned["assignee_agent"] == "ops_agent"
    assert assigned["assignment_state"] == "pending"

    # Only the assignee answers.
    conn
    |> call(admin_key, "accept_assignment", %{"input" => %{"number" => "B-7001"}})
    |> refused()

    conn
    |> call(member_key, "decline_assignment", %{
      "input" => %{"number" => "B-7001", "reason" => "x"}
    })
    |> refused()

    conn
    |> call(staff_key, "decline_assignment", %{"input" => %{"number" => "B-7001"}})
    |> refused()

    # The inbox by agent name.
    inbox = conn |> call(staff_key, "my_inbox", %{"input" => %{"agent" => "ops_agent"}}) |> ok()
    assert numbers(inbox) == ["B-7001"]
    inbox = conn |> call(staff_key, "my_inbox", %{"input" => %{"agent" => "codex"}}) |> ok()
    assert inbox["rows"] == []

    # Hand on to the mission member, who declines with a reason.
    handed =
      conn
      |> call(staff_key, "assign_backlog_item", %{
        "input" => %{"number" => "B-7001", "to" => "member@example.org"}
      })
      |> ok()

    assert handed["assignee"] == "member@example.org"
    assert handed["assignee_agent"] == nil

    declined =
      conn
      |> call(member_key, "decline_assignment", %{
        "input" => %{"number" => "B-7001", "reason" => "not my area"}
      })
      |> ok()

    assert declined["assignment_state"] == "declined"

    inbox = conn |> call(member_key, "my_inbox", %{"input" => %{}}) |> ok()
    assert inbox["rows"] == []

    # The decline is on the trail and on the admin's list of unowned tickets.
    trail =
      conn
      |> call(admin_key, "backlog_activity", %{
        "input" => %{"number" => "B-7001", "action" => "declined"}
      })
      |> ok()

    assert [%{"summary" => "not my area", "actor_email" => "member@example.org"}] =
             List.wrap(trail)

    unowned = conn |> call(admin_key, "list_unowned_backlog", %{"input" => %{}}) |> ok()
    assert "B-7001" in numbers(unowned)
    conn |> call(member_key, "list_unowned_backlog", %{"input" => %{}}) |> refused()

    cleared =
      conn
      |> call(admin_key, "unassign_backlog_item", %{"input" => %{"number" => "B-7001"}})
      |> ok()

    assert cleared["assignee"] == nil
    assert cleared["assignment_state"] == nil
  end

  test "assigning is refused for an unassignable person and for a ticket the caller cannot read",
       ctx do
    %{conn: conn, admin_key: admin_key, member_key: member_key} = ctx

    body =
      conn
      |> call(admin_key, "assign_backlog_item", %{
        "input" => %{"number" => "B-7001", "to" => "stranger@example.org"}
      })
      |> refused()

    assert body =~ "can't be assigned"

    body =
      conn
      |> call(member_key, "assign_backlog_item", %{
        "input" => %{"number" => "B-7002", "to" => "me"}
      })
      |> refused()

    refute body =~ "other one"
    assert {:ok, %{assignee_id: nil}} = BacklogItem.by_number("B-7002", authorize?: false)
  end

  test "list_assignees: the people of the mission plus admins, and nothing about other missions",
       ctx do
    %{conn: conn, admin: admin, member_key: member_key, stranger_key: stranger_key} = ctx
    {:ok, _} = TicketOwner.set("inbox-mine", "staff@example.org", admin)

    answer = call(conn, member_key, "list_assignees", %{"input" => %{"project" => "inbox-mine"}})
    people = ok(answer)

    labels = Enum.map(people["people"], & &1["label"])

    assert Enum.sort(labels) ==
             [
               "member@example.org",
               "owner@example.org",
               "staff@example.org",
               "viewer@example.org"
             ]

    staff = Enum.find(people["people"], &(&1["label"] == "staff@example.org"))
    assert staff["role"] == "admin"
    assert staff["agents"] == ["ops_agent"]
    assert staff["ticket_owner"] == true

    assert Enum.find(people["people"], &(&1["label"] == "owner@example.org"))["role"] ==
             "platform admin"

    refute answer.resp_body =~ "stranger@example.org"

    # Another mission, and one that does not exist, read the same.
    a =
      conn
      |> call(member_key, "list_assignees", %{"input" => %{"project" => "inbox-other"}})
      |> refused()

    b =
      conn
      |> call(member_key, "list_assignees", %{"input" => %{"project" => "no-such-mission"}})
      |> refused()

    refute a =~ "stranger@example.org"
    assert String.replace(a, "inbox-other", "X") == String.replace(b, "no-such-mission", "X")

    theirs =
      conn
      |> call(stranger_key, "list_assignees", %{"input" => %{"project" => "inbox-other"}})
      |> ok()

    assert Enum.sort(Enum.map(theirs["people"], & &1["label"])) == [
             "owner@example.org",
             "stranger@example.org"
           ]
  end

  test "listing rows carry the people, and the assignee facet filters", ctx do
    %{conn: conn, admin_key: admin_key, member_key: member_key} = ctx

    conn
    |> call(admin_key, "assign_backlog_item", %{
      "input" => %{"number" => "B-7001", "to" => "member@example.org"}
    })
    |> ok()

    page = conn |> call(admin_key, "list_backlog", %{"input" => %{"limit" => 200}}) |> ok()
    row = Enum.find(page["rows"], &(&1["number"] == "B-7001"))
    assert row["assignee"] == "member@example.org"
    assert row["requester"] == "owner@example.org"
    assert row["assignment_state"] == "pending"

    page = conn |> call(member_key, "list_backlog", %{"input" => %{"assignee" => "me"}}) |> ok()
    assert numbers(page) == ["B-7001"]

    page =
      conn
      |> call(admin_key, "search_backlog", %{"input" => %{"assignee" => "member@example.org"}})
      |> ok()

    assert numbers(page) == ["B-7001"]

    page =
      conn |> call(admin_key, "search_backlog", %{"input" => %{"assignee" => "none"}}) |> ok()

    assert "B-7002" in numbers(page)
    refute "B-7001" in numbers(page)

    page =
      conn
      |> call(admin_key, "search_backlog", %{"input" => %{"assignee" => "nobody@example.org"}})
      |> ok()

    assert page["rows"] == []
  end

  test "the requester withdraws; an admin triages and sets the ticket owner", ctx do
    %{conn: conn, admin_key: admin_key, member_key: member_key, staff_key: staff_key} = ctx

    sent =
      conn
      |> call(member_key, "send_ticket", %{
        "input" => %{"title" => "t", "project" => "inbox-mine"}
      })
      |> ok()

    second =
      conn
      |> call(member_key, "send_ticket", %{
        "input" => %{"title" => "u", "project" => "inbox-mine"}
      })
      |> ok()

    unowned = conn |> call(admin_key, "list_unowned_backlog", %{"input" => %{}}) |> ok()
    assert sent["number"] in numbers(unowned)

    conn
    |> call(staff_key, "withdraw_ticket", %{"input" => %{"number" => sent["number"]}})
    |> refused()

    withdrawn =
      conn
      |> call(member_key, "withdraw_ticket", %{
        "input" => %{"number" => sent["number"], "reason" => "solved"}
      })
      |> ok()

    assert withdrawn["status"] == "deferred"

    conn
    |> call(member_key, "triage_backlog_item", %{
      "number" => second["number"],
      "input" => %{"impact" => 5}
    })
    |> refused()

    conn
    |> call(admin_key, "triage_backlog_item", %{
      "number" => second["number"],
      "input" => %{"impact" => 4}
    })
    |> ok()

    assert {:ok, %{needs_triage: false, impact: 4}} =
             BacklogItem.by_number(second["number"], authorize?: false)

    conn
    |> call(member_key, "withdraw_ticket", %{"input" => %{"number" => second["number"]}})
    |> refused()

    conn
    |> call(member_key, "set_ticket_owner", %{
      "input" => %{"project" => "inbox-mine", "email" => "staff@example.org"}
    })
    |> refused()

    owner =
      conn
      |> call(admin_key, "set_ticket_owner", %{
        "input" => %{"project" => "inbox-mine", "email" => "staff@example.org"}
      })
      |> ok()

    assert owner == %{"project" => "inbox-mine", "ticket_owner" => "staff@example.org"}

    cleared =
      conn
      |> call(admin_key, "set_ticket_owner", %{"input" => %{"project" => "inbox-mine"}})
      |> ok()

    assert cleared["ticket_owner"] == nil
  end

  test "a mission user's inbox and sent list never show another mission's ticket", ctx do
    %{conn: conn, admin_key: admin_key, stranger_key: stranger_key, member_key: member_key} = ctx

    conn
    |> call(admin_key, "assign_backlog_item", %{
      "input" => %{"number" => "B-7002", "to" => "stranger@example.org"}
    })
    |> ok()

    assert conn |> call(stranger_key, "my_inbox", %{"input" => %{}}) |> ok() |> numbers() == [
             "B-7002"
           ]

    inbox = conn |> call(member_key, "my_inbox", %{"input" => %{}}) |> ok()
    assert inbox["rows"] == []

    assert conn |> call(member_key, "my_sent", %{"input" => %{}}) |> ok() |> Access.get("rows") ==
             []
  end
end

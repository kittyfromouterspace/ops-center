defmodule OpsCenterWeb.InboxLiveTest do
  @moduledoc """
  B-5425: the Inbox page, the "Waiting for you" section it shares with the
  Backlog page, the sidebar badge, the Mission Control counts, and the people
  on the ticket page. One module answers all of them
  (`OpsCenter.Planning.Inbox`), so they agree.

  Roles: admin; `:user` in the default member scope; a mission user who is a
  member; a mission user who is a viewer.
  """
  use OpsCenterWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.Inbox
  alias OpsCenter.Planning.TicketOwner
  alias OpsCenterWeb.Nav

  setup do
    prev = Application.get_env(:ops_center, :user_role_scope)
    Application.delete_env(:ops_center, :user_role_scope)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center, :user_role_scope, prev),
        else: Application.delete_env(:ops_center, :user_role_scope)
    end)

    admin = Factory.create!(:admin, %{email: "admin@example.org"})
    boss = Factory.create!(:admin, %{email: "boss@example.org"})
    mine = Factory.create!(:project, %{slug: "page-mine", name: "Page mine"})
    other = Factory.create!(:project, %{slug: "page-other", name: "Page other"})

    member = member!(mine, :mission_user, :member, "member@example.org")
    viewer = member!(mine, :mission_user, :viewer, "viewer@example.org")
    user = member!(mine, :user, :member, "user@example.org")
    outsider = member!(other, :mission_user, :member, "outsider@example.org")

    %{
      admin: admin,
      boss: boss,
      mine: mine,
      other: other,
      member: member,
      viewer: viewer,
      user: user,
      outsider: outsider
    }
  end

  defp member!(project, platform_role, role, email) do
    user = Factory.create!(:user, %{platform_role: platform_role, email: email})

    ProjectMembership.add_member!(%{project_id: project.id, user_id: user.id, role: role},
      authorize?: false
    )

    user
  end

  defp ticket!(number, title, slugs, actor) do
    {:ok, item} =
      BacklogItem.create(%{number: number, title: title, project_slugs: slugs}, actor: actor)

    item
  end

  defp assign!(item, to, actor, opts \\ %{}) do
    {:ok, item} = BacklogItem.assign(item, to, opts, actor: actor)
    item
  end

  defp ask!(item, asked, text, actor) do
    {:ok, _} =
      BacklogItem.comment_from_page(item, %{comment: text, ask_user_id: asked.id}, actor: actor)

    :ok
  end

  defp open(user, path), do: build_conn() |> log_in_user(user) |> live(path)

  defp reload(number) do
    {:ok, item} = BacklogItem.by_number(number, authorize?: false)
    item
  end

  defp nav_item(user, href) do
    Enum.find(
      for(s <- Nav.sections(user, Nav.load(user)), i <- s.items, do: i),
      &(&1.href == href)
    )
  end

  describe "sidebar" do
    test "Inbox sits directly under Approvals and shows for every role", ctx do
      main = hd(Nav.sections(ctx.admin, Nav.load(ctx.admin)))
      hrefs = Enum.map(main.items, & &1.href)
      at = Enum.find_index(hrefs, &(&1 == "/approvals"))
      assert Enum.at(hrefs, at + 1) == "/inbox"

      for user <- [ctx.admin, ctx.user, ctx.member, ctx.viewer] do
        item = nav_item(user, "/inbox")
        assert item, "no Inbox entry for #{user.email}"
        assert item.label == Nav.title(:inbox)
        assert {:ok, _view, _html} = open(user, ~p"/inbox")
      end
    end

    test "the page title, the heading and the sidebar label are one word", ctx do
      {:ok, view, _} = open(ctx.member, ~p"/inbox")
      assert Nav.title(:inbox) == "Inbox"
      assert has_element?(view, "h1", "Inbox")
      assert page_title(view) =~ "Inbox"
    end
  end

  describe "one question and one pending assignment" do
    setup ctx do
      asked = ticket!("B-801", "Second release key", [], ctx.boss)
      ask!(asked, ctx.admin, "Is a second key all right?", ctx.boss)

      "B-802"
      |> ticket!("Renew the certificate", ["page-mine"], ctx.boss)
      |> assign!("admin@example.org", ctx.boss)

      :ok
    end

    test "Backlog section, Inbox page, sidebar badge and Mission Control agree", ctx do
      assert Inbox.counts(ctx.admin) == %{questions: 1, pending: 1, total: 2}
      assert nav_item(ctx.admin, "/inbox").badge == 2

      for path <- [~p"/inbox", ~p"/backlog"] do
        {:ok, view, _} = open(ctx.admin, path)
        assert has_element?(view, "#waiting-for-you #waiting-questions li", "B-801")

        assert has_element?(
                 view,
                 "#waiting-for-you #waiting-questions",
                 "Is a second key all right?"
               )

        assert has_element?(view, "#waiting-for-you #waiting-questions", "boss@example.org")
        assert has_element?(view, "#waiting-for-you a[href='/backlog/B-801#ticket-comment']")
        assert has_element?(view, "#waiting-for-you #assigned-B-802", "Renew the certificate")
        assert has_element?(view, "#waiting-for-you #assigned-B-802", "page-mine")
        assert has_element?(view, "#waiting-for-you #assigned-B-802", "boss@example.org")
        refute has_element?(view, "#waiting-questions li", "B-802")
      end

      {:ok, home, _} = open(ctx.admin, ~p"/")
      assert has_element?(home, "#needs-you-questions[href='/inbox']", "1")
      assert has_element?(home, "#needs-you-assigned[href='/inbox']", "1")
      assert has_element?(home, "#needs-you-assigned", "Tickets assigned to you")
    end

    test "an accepted ticket stays listed but no longer counts", ctx do
      {:ok, view, _} = open(ctx.admin, ~p"/inbox")
      view |> element("#accept-B-802") |> render_click()

      assert reload("B-802").assignment_state == :accepted
      assert has_element?(view, "#assigned-B-802", "Accepted")
      refute has_element?(view, "#accept-B-802")
      assert Inbox.counts(ctx.admin) == %{questions: 1, pending: 0, total: 1}
      assert nav_item(ctx.admin, "/inbox").badge == 1

      {:ok, home, _} = open(ctx.admin, ~p"/")
      assert has_element?(home, "#needs-you-assigned", "0")
    end

    test "a question on a ticket assigned to the same person shows once, under Assigned", ctx do
      ask!(reload("B-802"), ctx.admin, "Which domain?", ctx.boss)

      {:ok, view, _} = open(ctx.admin, ~p"/inbox")
      assert has_element?(view, "#assigned-B-802", "Question waiting")
      refute has_element?(view, "#waiting-questions li", "B-802")
      assert has_element?(view, "#waiting-questions li", "B-801")
      assert Inbox.counts(ctx.admin).total == 2
    end
  end

  describe "answering an assignment" do
    setup ctx do
      "B-810"
      |> ticket!("Broken link on the start page", ["page-mine"], ctx.admin)
      |> assign!("member@example.org", ctx.admin)

      :ok
    end

    test "decline asks for a reason", ctx do
      {:ok, view, _} = open(ctx.member, ~p"/inbox")
      view |> element("#decline-B-810") |> render_click()

      view |> form("#decline-form", decline: %{reason: ""}) |> render_submit()
      assert reload("B-810").assignment_state == :pending

      view |> form("#decline-form", decline: %{reason: "Not my area"}) |> render_submit()
      assert reload("B-810").assignment_state == :declined
      refute has_element?(view, "#assigned-B-810")
      assert has_element?(view, "#waiting-for-you", "Nothing is waiting for you")
    end

    test "hand on offers the people of the mission and the admins, nobody else", ctx do
      {:ok, view, _} = open(ctx.member, ~p"/inbox")
      view |> element("#hand-on-B-810") |> render_click()

      options = view |> element("#hand-on-form select") |> render()
      assert options =~ "viewer@example.org"
      assert options =~ "admin@example.org"
      refute options =~ "outsider@example.org"

      view |> form("#hand-on-form", hand_on: %{to: "viewer@example.org"}) |> render_submit()

      item = reload("B-810")
      assert item.assignee_id == ctx.viewer.id
      assert item.assignment_state == :pending
      refute has_element?(view, "#assigned-B-810")
    end

    test "a viewer can be assigned and accepts, but has no form to send", ctx do
      "B-811"
      |> ticket!("Check the imprint", ["page-mine"], ctx.admin)
      |> assign!("viewer@example.org", ctx.admin)

      {:ok, view, _} = open(ctx.viewer, ~p"/inbox")
      view |> element("#accept-B-811") |> render_click()
      assert reload("B-811").assignment_state == :accepted

      view |> element("#send-ticket-open") |> render_click()
      refute has_element?(view, "#send-ticket-form")
      assert has_element?(view, "#send-ticket-none", "member of a mission")
    end

    test "an event for a ticket assigned to someone else changes nothing", ctx do
      {:ok, view, _} = open(ctx.viewer, ~p"/inbox")
      render_hook(view, "inbox_accept", %{"number" => "B-810"})
      assert reload("B-810").assignment_state == :pending
    end
  end

  describe "a mission user" do
    test "sees both kinds, for their own missions only", ctx do
      own = ticket!("B-820", "Own mission ticket", ["page-mine"], ctx.admin)
      assign!(own, "member@example.org", ctx.admin)
      foreign = ticket!("B-821", "Other mission ticket", ["page-other"], ctx.admin)
      assign!(foreign, "outsider@example.org", ctx.admin)

      # Only admins can be asked today (AskablePerson), so the question rows
      # are written directly: one on a ticket of the member's mission, one on
      # a ticket they may not read.
      for {item, text} <- [{own, "Can you check the footer?"}, {foreign, "Hidden question"}] do
        Ash.Seed.seed!(BacklogActivity, %{
          backlog_item_id: item.id,
          actor_id: ctx.admin.id,
          action: :commented,
          summary: text,
          metadata: %{"via" => "page", "asked_user_id" => ctx.member.id}
        })
      end

      {:ok, view, html} = open(ctx.member, ~p"/inbox")
      assert has_element?(view, "#assigned-B-820", "Question waiting")
      refute html =~ "B-821"
      refute html =~ "Hidden question"
      refute html =~ "outsider@example.org"
      assert nav_item(ctx.member, "/inbox").badge == 1
    end

    test "opens the ticket page of a ticket they may read, and no other", ctx do
      "B-822"
      |> ticket!("Readable", ["page-mine"], ctx.admin)
      |> assign!("member@example.org", ctx.admin)

      ticket!("B-823", "Secret plan of the other mission", ["page-other"], ctx.admin)

      {:ok, view, _} = open(ctx.member, ~p"/backlog/B-822")
      assert has_element?(view, "#ticket-people", "member@example.org")
      assert has_element?(view, "#ticket-people", "Pending")
      refute has_element?(view, "#ticket-supersede")

      {:ok, _view, html} = open(ctx.member, ~p"/backlog/B-823")
      assert html =~ "B-823 not found"
      refute html =~ "Secret plan"
    end

    test "the Backlog list stays closed to them", ctx do
      assert {:error, {:live_redirect, %{to: "/missions"}}} = open(ctx.member, ~p"/backlog")
    end
  end

  describe "send a ticket" do
    test "a member sends to their mission and gets the number; it goes to the ticket owner",
         ctx do
      {:ok, _} = TicketOwner.set("page-mine", "admin@example.org", ctx.admin)

      {:ok, view, _} = open(ctx.member, ~p"/inbox")
      view |> element("#send-ticket-open") |> render_click()

      missions = view |> element("#send-ticket-form select[name='ticket[project]']") |> render()
      assert missions =~ "Page mine"
      refute missions =~ "Page other"

      view
      |> form("#send-ticket-form",
        ticket: %{project: "page-mine", title: "Footer shows last year", body: "On every page."}
      )
      |> render_submit()

      [sent] = Inbox.sent(ctx.member)
      assert sent.title == "Footer shows last year"
      assert sent.assignee_id == ctx.admin.id
      assert sent.needs_triage
      assert has_element?(view, "#send-ticket-done", sent.number)
      refute has_element?(view, "#send-ticket-form")

      {:ok, view, _} = open(ctx.member, ~p"/inbox?tab=sent")
      assert has_element?(view, "#sent-#{sent.number}", "Footer shows last year")
      assert has_element?(view, "#sent-#{sent.number}", "admin@example.org")
      assert has_element?(view, "#sent-#{sent.number}", "Pending")
    end

    test "send to a named person of the mission", ctx do
      {:ok, view, _} = open(ctx.user, ~p"/inbox?new=1&mission=page-mine")
      people = view |> element("#send-ticket-form select[name='ticket[to]']") |> render()
      assert people =~ "member@example.org"
      refute people =~ "outsider@example.org"

      view
      |> form("#send-ticket-form",
        ticket: %{project: "page-mine", title: "Typo in the menu", to: "member@example.org"}
      )
      |> render_submit()

      [sent] = Inbox.sent(ctx.user)
      assert sent.assignee_id == ctx.member.id
    end

    test "a mission the person is not in is refused, with the text kept", ctx do
      {:ok, view, _} = open(ctx.member, ~p"/inbox")
      view |> element("#send-ticket-open") |> render_click()

      render_hook(view, "send_ticket", %{
        "ticket" => %{"project" => "page-other", "title" => "Let me in", "body" => ""}
      })

      assert Inbox.sent(ctx.member) == []
      assert has_element?(view, "#send-ticket-error")

      assert view |> element("#send-ticket-form input[name='ticket[title]']") |> render() =~
               "Let me in"
    end

    test "an admin may send to any mission", ctx do
      {:ok, view, _} = open(ctx.admin, ~p"/inbox")
      view |> element("#send-ticket-open") |> render_click()
      missions = view |> element("#send-ticket-form select[name='ticket[project]']") |> render()
      assert missions =~ "Page mine"
      assert missions =~ "Page other"
    end
  end

  describe "empty and compact" do
    test "nothing waiting says so, on the Inbox and under Sent", ctx do
      {:ok, view, _} = open(ctx.user, ~p"/inbox")
      assert has_element?(view, "#waiting-for-you", "Nothing is waiting for you")

      {:ok, view, _} = open(ctx.user, ~p"/inbox?tab=sent")
      assert has_element?(view, "#inbox-sent", "You have not sent a ticket")
    end

    test "the Backlog page shows no section when nothing waits, five rows when more do", ctx do
      {:ok, view, _} = open(ctx.admin, ~p"/backlog")
      refute has_element?(view, "#waiting-for-you")

      for n <- 830..835 do
        "B-#{n}"
        |> ticket!("Ticket #{n}", ["page-mine"], ctx.boss)
        |> assign!("admin@example.org", ctx.boss)
      end

      {:ok, view, _} = open(ctx.admin, ~p"/backlog")

      assert view
             |> render()
             |> Floki.parse_document!()
             |> Floki.find("#waiting-assigned li")
             |> length() == 5

      assert has_element?(view, "#waiting-for-you a[href='/inbox']", "Open inbox")

      {:ok, view, _} = open(ctx.admin, ~p"/inbox")

      assert view
             |> render()
             |> Floki.parse_document!()
             |> Floki.find("#waiting-assigned li")
             |> length() == 6
    end
  end

  describe "ticket page" do
    setup ctx do
      {:ok, item} =
        BacklogItem.submit(%{title: "Footer shows last year", project: "page-mine"},
          actor: ctx.member
        )

      %{number: item.number}
    end

    test "shows who asked, who is on it and the state", ctx do
      assign!(reload(ctx.number), "admin@example.org", ctx.boss, %{to_agent: "ops_agent"})

      {:ok, view, _} = open(ctx.boss, ~p"/backlog/#{ctx.number}")
      assert has_element?(view, "#ticket-people", "member@example.org")
      assert has_element?(view, "#ticket-people", "admin@example.org")
      assert has_element?(view, "#ticket-people", "ops_agent")
      assert has_element?(view, "#ticket-people", "Pending")
      assert has_element?(view, "#ticket-people", "Needs triage")
    end

    test "the requester changes the assignee and clears it", ctx do
      {:ok, view, _} = open(ctx.member, ~p"/backlog/#{ctx.number}")

      options = view |> element("#ticket-assign-form select") |> render()
      assert options =~ "viewer@example.org"
      refute options =~ "outsider@example.org"

      view |> form("#ticket-assign-form", assign: %{to: "viewer@example.org"}) |> render_submit()
      assert reload(ctx.number).assignee_id == ctx.viewer.id
      assert has_element?(view, "#ticket-people", "viewer@example.org")

      view |> element("#ticket-unassign") |> render_click()
      assert reload(ctx.number).assignee_id == nil
    end

    test "the requester can comment; a member who is neither requester nor assignee cannot change anything",
         ctx do
      {:ok, view, _} = open(ctx.member, ~p"/backlog/#{ctx.number}")
      refute has_element?(view, "#ticket-comment-form select")

      view
      |> form("#ticket-comment-form", comment: %{text: "It is on every page."})
      |> render_submit()

      assert has_element?(view, "#ticket-activity", "It is on every page.")

      {:ok, view, _} = open(ctx.user, ~p"/backlog/#{ctx.number}")
      assert has_element?(view, "#ticket-people", "member@example.org")
      refute has_element?(view, "#ticket-assign-form")
      refute has_element?(view, "#ticket-comment-form")

      render_hook(view, "assign", %{"assign" => %{"to" => "user@example.org"}})
      assert reload(ctx.number).assignee_id == nil
    end
  end

  describe "backlog list" do
    test "has an assignee column and an Assigned to filter", ctx do
      "B-840"
      |> ticket!("Assigned to admin", [], ctx.boss)
      |> assign!("admin@example.org", ctx.boss)

      "B-841"
      |> ticket!("Assigned to boss", [], ctx.admin)
      |> assign!("boss@example.org", ctx.admin)

      ticket!("B-842", "Assigned to nobody", [], ctx.boss)

      {:ok, view, html} = open(ctx.admin, ~p"/backlog")
      assert html =~ "Assignee"
      assert has_element?(view, "#backlog-row-B-841", "boss@example.org")

      filter = fn value ->
        view
        |> form("#backlog-filter-form", %{"assignee" => value})
        |> render_change()
      end

      mine = filter.("me")
      assert mine =~ "B-840"
      refute mine =~ "B-841"
      refute mine =~ "B-842"

      nobody = filter.("none")
      assert nobody =~ "B-842"
      refute nobody =~ "B-840"

      person = filter.(ctx.boss.id)
      assert person =~ "B-841"
      refute person =~ "B-840"
    end
  end
end

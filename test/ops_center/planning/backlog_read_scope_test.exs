defmodule OpsCenter.Planning.BacklogReadScopeTest do
  @moduledoc """
  B-5423: a mission user reads a backlog ticket when it has no mission, or is
  linked to a mission they are a member of (owner decision 2026-12-27). A
  ticket linked only to other missions is hidden. The same rule covers the
  ticket, its activity trail and its claims, on every read path a non-admin
  key can reach. Admins, platform users and agent keys read everything.
  """
  use OpsCenter.DataCase, async: true

  alias Ash.Error.Forbidden
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogClaim
  alias OpsCenter.Planning.BacklogItem
  alias OpsCenter.Planning.BacklogItemProject

  require Ash.Query

  setup do
    n = System.unique_integer([:positive])
    mine = Factory.create!(:project, %{slug: "mine-#{n}"})
    other = Factory.create!(:project, %{slug: "other-#{n}"})

    admin = Factory.create!(:admin)
    staff = Factory.create!(:user)
    member = Factory.create!(:user, %{platform_role: :mission_user})
    viewer = Factory.create!(:user, %{platform_role: :mission_user})
    outsider = Factory.create!(:user, %{platform_role: :mission_user})
    agent = Factory.create!(:user, %{platform_role: :mission_user, agent_principal: true})

    for {user, role} <- [{member, :member}, {viewer, :viewer}] do
      ProjectMembership.add_member!(%{project_id: mine.id, user_id: user.id, role: role},
        authorize?: false
      )
    end

    soak_until = DateTime.shift(DateTime.utc_now(), hour: -1)

    # One live, one shipped and one elapsed soak per scope, so every read
    # action has a row on each side of the line.
    tickets =
      for {scope, slugs} <- [mine: [mine.slug], other: [other.slug], none: []],
          {kind, attrs} <- [
            live: %{status: :open},
            shipped: %{status: :shipped},
            soak: %{status: :soak, soak_until: soak_until}
          ],
          into: %{} do
        number = "B-#{n}#{:erlang.phash2({scope, kind}, 9000) + 1000}"

        {:ok, item} =
          Factory.create_ticket(
            Map.merge(
              %{number: number, title: "#{scope} #{kind} needle#{n}", project_slugs: slugs},
              Map.delete(attrs, :soak_until)
            ),
            actor: admin
          )

        item =
          if attrs[:soak_until] do
            BacklogItem.update!(item, %{soak_until: attrs.soak_until}, actor: admin)
          else
            item
          end

        {:ok, _} = BacklogItem.comment(item, %{summary: "note on #{scope} #{kind}"}, actor: admin)

        # Two live claims each: every live ticket is forked.
        if kind == :live do
          for host <- ["host-a", "host-b"] do
            {:ok, _} =
              run_claim(:claim, %{number: number, agent: "claude_code", host: host}, admin)
          end
        end

        {{scope, kind}, item}
      end

    %{
      needle: "needle#{n}",
      mine: mine,
      other: other,
      admin: admin,
      staff: staff,
      member: member,
      viewer: viewer,
      outsider: outsider,
      agent: agent,
      tickets: tickets
    }
  end

  defp run_claim(action, args, actor) do
    BacklogClaim
    |> Ash.ActionInput.for_action(action, args, actor: actor, authorize?: true)
    |> Ash.run_action()
  end

  defp run_listing(action, args, actor) do
    {:ok, page} =
      BacklogItem
      |> Ash.ActionInput.for_action(action, args, actor: actor, authorize?: true)
      |> Ash.run_action()

    page
  end

  defp numbers(rows), do: MapSet.new(rows, & &1.number)
  defp row_numbers(page), do: MapSet.new(page["rows"], & &1["number"])

  defp number_set(tickets, keys), do: MapSet.new(keys, &tickets[&1].number)

  defp ids(tickets, scope), do: for({{^scope, _}, item} <- tickets, do: item.id)

  defp all_numbers(tickets), do: tickets |> Map.values() |> numbers()

  # Only this test's rows: the suite is async and other tests file tickets.
  defp ours(set, tickets), do: MapSet.intersection(set, all_numbers(tickets))

  describe "ticket reads as a mission member" do
    test "the primary read returns only tickets of the member's missions", %{
      member: member,
      tickets: t
    } do
      {:ok, rows} = BacklogItem.list(actor: member)

      assert ours(numbers(rows), t) ==
               number_set(t, [
                 {:mine, :live},
                 {:none, :live},
                 {:mine, :shipped},
                 {:none, :shipped},
                 {:mine, :soak},
                 {:none, :soak}
               ])
    end

    test "by_number finds an own ticket and not another mission's or an unlinked one", %{
      member: member,
      tickets: t
    } do
      assert {:ok, item} = BacklogItem.by_number(t[{:mine, :live}].number, actor: member)
      assert item.live_claim_count == 2

      assert {:error, _} = BacklogItem.by_number(t[{:other, :live}].number, actor: member)
      assert {:ok, _} = BacklogItem.by_number(t[{:none, :live}].number, actor: member)
    end

    test "get by id is scoped the same way", %{member: member, tickets: t} do
      assert {:ok, _} = BacklogItem.get(t[{:mine, :live}].id, actor: member)
      assert {:error, _} = BacklogItem.get(t[{:other, :live}].id, actor: member)
      assert {:ok, _} = BacklogItem.get(t[{:none, :live}].id, actor: member)
    end

    test "active, history, soaking, soak_due and forked are scoped", %{member: member, tickets: t} do
      {:ok, active} = BacklogItem.active(actor: member)

      assert ours(numbers(active), t) ==
               number_set(t, [{:mine, :live}, {:none, :live}, {:mine, :soak}, {:none, :soak}])

      {:ok, history} = BacklogItem.history(actor: member)
      assert ours(numbers(history), t) == number_set(t, [{:mine, :shipped}, {:none, :shipped}])

      {:ok, soaking} = BacklogItem.soaking(actor: member)
      assert ours(numbers(soaking), t) == number_set(t, [{:mine, :soak}, {:none, :soak}])

      {:ok, due} = BacklogItem.soak_due(actor: member)
      assert ours(numbers(due), t) == number_set(t, [{:mine, :soak}, {:none, :soak}])

      {:ok, forked} = BacklogItem.forked(actor: member)
      assert ours(numbers(forked), t) == number_set(t, [{:mine, :live}, {:none, :live}])
    end

    test "search does not match other missions' tickets, by text or by facet", %{
      member: member,
      other: other,
      needle: needle,
      tickets: t
    } do
      {:ok, hits} = BacklogItem.search(%{query: needle}, actor: member)

      assert numbers(hits) ==
               number_set(t, [
                 {:mine, :live},
                 {:none, :live},
                 {:mine, :shipped},
                 {:none, :shipped},
                 {:mine, :soak},
                 {:none, :soak}
               ])

      {:ok, hits} = BacklogItem.search(%{query: t[{:other, :live}].number}, actor: member)
      assert hits == []

      {:ok, hits} = BacklogItem.search(%{project: other.slug}, actor: member)
      assert hits == []

      {:ok, hits} = BacklogItem.by_project(other.slug, actor: member)
      assert hits == []
    end

    test "a viewer of the mission reads its tickets too", %{viewer: viewer, tickets: t} do
      {:ok, rows} = BacklogItem.list(actor: viewer)

      assert ours(numbers(rows), t) ==
               number_set(t, [
                 {:mine, :live},
                 {:none, :live},
                 {:mine, :shipped},
                 {:none, :shipped},
                 {:mine, :soak},
                 {:none, :soak}
               ])
    end

    test "a mission user with no membership reads only tickets with no mission", %{
      outsider: outsider,
      tickets: t
    } do
      {:ok, rows} = BacklogItem.list(actor: outsider)

      assert ours(numbers(rows), t) ==
               number_set(t, [{:none, :live}, {:none, :shipped}, {:none, :soak}])
    end

    test "a mission user map with no id reads only tickets with no mission", %{tickets: t} do
      {:ok, rows} = BacklogItem.list(actor: %{platform_role: :mission_user})

      assert ours(numbers(rows), t) ==
               number_set(t, [{:none, :live}, {:none, :shipped}, {:none, :soak}])
    end

    test "a ticket with two missions is readable by a member of one of them", %{
      member: member,
      outsider: outsider,
      admin: admin,
      mine: mine,
      other: other,
      tickets: t
    } do
      {:ok, shared} =
        BacklogItem.update(t[{:other, :live}], %{project_slugs: [other.slug, mine.slug]}, actor: admin)

      assert {:ok, item} = BacklogItem.by_number(shared.number, actor: member)
      assert item.live_claim_count == 2
      assert {:ok, [_ | _]} = BacklogActivity.for_number(shared.number, actor: member)
      assert {:ok, [_, _]} = BacklogClaim.for_item(shared.id, actor: member)

      # Still linked, though not to a mission of theirs: hidden.
      assert {:error, _} = BacklogItem.by_number(shared.number, actor: outsider)
      assert {:ok, []} = BacklogActivity.for_number(shared.number, actor: outsider)
    end
  end

  describe "compact listings (the MCP generic actions) as a mission member" do
    test "queue, archive, soak_queue, graduation_queue and forked_queue are scoped", %{
      member: member,
      tickets: t
    } do
      page = run_listing(:queue, %{limit: 200}, member)

      assert ours(row_numbers(page), t) ==
               number_set(t, [{:mine, :live}, {:none, :live}, {:mine, :soak}, {:none, :soak}])

      page = run_listing(:archive, %{limit: 200}, member)
      assert ours(row_numbers(page), t) == number_set(t, [{:mine, :shipped}, {:none, :shipped}])

      page = run_listing(:soak_queue, %{limit: 200}, member)
      assert ours(row_numbers(page), t) == number_set(t, [{:mine, :soak}, {:none, :soak}])

      page = run_listing(:graduation_queue, %{limit: 200}, member)
      assert ours(row_numbers(page), t) == number_set(t, [{:mine, :soak}, {:none, :soak}])

      page = run_listing(:forked_queue, %{limit: 200}, member)
      assert ours(row_numbers(page), t) == number_set(t, [{:mine, :live}, {:none, :live}])
    end

    test "find returns only own tickets and its total does not count the others", %{
      member: member,
      needle: needle,
      tickets: t
    } do
      page = run_listing(:find, %{query: needle}, member)

      assert row_numbers(page) ==
               number_set(t, [
                 {:mine, :live},
                 {:none, :live},
                 {:mine, :shipped},
                 {:none, :shipped},
                 {:mine, :soak},
                 {:none, :soak}
               ])

      # The total is a count over the same scope: 9 tickets carry the needle.
      assert page["total"] == 6
    end
  end

  describe "activity trail as a mission member" do
    test "for_number returns an own ticket's trail and nothing for the others", %{
      member: member,
      tickets: t
    } do
      {:ok, rows} = BacklogActivity.for_number(t[{:mine, :live}].number, actor: member)
      assert Enum.any?(rows, &(&1.summary == "note on mine live"))

      assert {:ok, []} = BacklogActivity.for_number(t[{:other, :live}].number, actor: member)
      assert {:ok, [_ | _]} = BacklogActivity.for_number(t[{:none, :live}].number, actor: member)
    end

    test "for_item, recent and the primary read are scoped", %{member: member, tickets: t} do
      assert {:ok, [_ | _]} = BacklogActivity.for_item(t[{:mine, :live}].id, actor: member)
      assert {:ok, []} = BacklogActivity.for_item(t[{:other, :live}].id, actor: member)
      assert {:ok, [_ | _]} = BacklogActivity.for_item(t[{:none, :live}].id, actor: member)

      hidden = MapSet.new(ids(t, :other))

      {:ok, recent} = BacklogActivity.recent(actor: member)
      refute Enum.any?(recent, &MapSet.member?(hidden, &1.backlog_item_id))

      all = Ash.read!(BacklogActivity, actor: member)
      refute Enum.any?(all, &MapSet.member?(hidden, &1.backlog_item_id))
      assert Enum.any?(all, &(&1.backlog_item_id == t[{:mine, :live}].id))
    end
  end

  describe "questions waiting for the caller (B-78)" do
    test "a question on a ticket the caller cannot read is not listed", %{
      member: member,
      admin: admin,
      tickets: t
    } do
      for scope <- [:mine, :other, :none] do
        {:ok, _} =
          BacklogActivity.create(
            %{
              backlog_item_id: t[{scope, :live}].id,
              actor_id: admin.id,
              action: :commented,
              summary: "question on #{scope}",
              metadata: %{"via" => "page", "asked_user_id" => member.id}
            },
            authorize?: false
          )
      end

      {:ok, waiting} = BacklogActivity.waiting_for_me(actor: member)
      assert Enum.map(waiting, & &1.summary) == ["question on mine", "question on none"]
    end
  end

  describe "claims as a mission member" do
    test "live, for_item and the primary read are scoped", %{member: member, tickets: t} do
      hidden = MapSet.new(ids(t, :other))

      {:ok, live} = BacklogClaim.live(actor: member)
      refute Enum.any?(live, &MapSet.member?(hidden, &1.backlog_item_id))
      assert Enum.count(live, &(&1.backlog_item_id == t[{:mine, :live}].id)) == 2

      {:ok, by_number} = BacklogClaim.live(%{number: t[{:other, :live}].number}, actor: member)
      assert by_number == []

      assert {:ok, [_, _]} = BacklogClaim.for_item(t[{:mine, :live}].id, actor: member)
      assert {:ok, []} = BacklogClaim.for_item(t[{:other, :live}].id, actor: member)
      assert {:ok, [_, _]} = BacklogClaim.for_item(t[{:none, :live}].id, actor: member)

      {:ok, all} = BacklogClaim.list(actor: member)
      refute Enum.any?(all, &MapSet.member?(hidden, &1.backlog_item_id))
    end

    test "claiming a ticket the caller cannot read answers as if it did not exist", %{
      member: member,
      tickets: t
    } do
      for scope <- [:other] do
        item = t[{scope, :live}]

        assert {:error, error} =
                 run_claim(:claim, %{number: item.number, agent: "codex", host: "laptop"}, member)

        message = Exception.message(error)
        assert message =~ "no backlog item #{item.number}"
        refute message =~ item.title

        claims =
          BacklogClaim
          |> Ash.Query.filter(backlog_item_id == ^item.id and agent == "codex")
          |> Ash.read!(authorize?: false)

        assert claims == []
      end
    end

    test "mark_implemented and release are refused the same way and change nothing", %{
      member: member,
      tickets: t
    } do
      item = t[{:other, :live}]

      assert {:error, _} =
               run_claim(
                 :mark_implemented,
                 %{number: item.number, agent: "codex", host: "laptop"},
                 member
               )

      assert {:error, error} =
               run_claim(
                 :release,
                 %{number: item.number, agent: "claude_code", host: "host-a"},
                 member
               )

      assert Exception.message(error) =~ "no backlog item #{item.number}"

      {:ok, reloaded} = BacklogItem.by_number(item.number, authorize?: false)
      assert reloaded.status == :open
      assert reloaded.live_claim_count == 2
    end

    test "a member can still claim a ticket of their mission, and sees the fork", %{
      member: member,
      tickets: t
    } do
      assert {:ok, result} =
               run_claim(
                 :claim,
                 %{number: t[{:mine, :live}].number, agent: "codex", host: "laptop"},
                 member
               )

      assert result["forked"] == true
      assert length(result["other_claimants"]) == 2
    end
  end

  describe "writes stay as they were" do
    test "a mission user cannot edit, comment on or ship a ticket with no mission", %{
      member: member,
      tickets: t
    } do
      item = t[{:none, :live}]

      assert {:error, %Forbidden{}} =
               BacklogItem.update(item, %{title: "x"}, actor: member)

      assert {:error, %Forbidden{}} =
               BacklogItem.comment(item, %{summary: "x"}, actor: member)

      assert {:error, %Forbidden{}} =
               BacklogItem.ship(item, %{summary: "x"}, actor: member)
    end

    test "a mission user can claim and release a ticket with no mission", %{
      member: member,
      tickets: t
    } do
      number = t[{:none, :live}].number

      assert {:ok, %{"status" => "ok", "forked" => true}} =
               run_claim(:claim, %{number: number, agent: "codex", host: "laptop"}, member)

      assert {:ok, %{"status" => "ok"}} =
               run_claim(:release, %{number: number, agent: "codex", host: "laptop"}, member)
    end

    test "a mission user cannot mark a ticket with no mission implemented", %{
      member: member,
      tickets: t
    } do
      item = t[{:none, :live}]

      assert {:error, error} =
               run_claim(
                 :mark_implemented,
                 %{number: item.number, agent: "codex", host: "laptop"},
                 member
               )

      assert Exception.message(error) =~ "member of one of its missions"

      {:ok, reloaded} = BacklogItem.by_number(item.number, authorize?: false)
      assert reloaded.status == :open
    end

    test "a mission member can mark a ticket of their mission implemented", %{
      member: member,
      tickets: t
    } do
      item = t[{:mine, :live}]

      assert {:ok, %{"backlog_status" => "implemented_local"}} =
               run_claim(
                 :mark_implemented,
                 %{number: item.number, agent: "codex", host: "laptop"},
                 member
               )
    end
  end

  describe "mission links" do
    test "a mission member reads only the links of their missions", %{
      member: member,
      mine: mine,
      tickets: t
    } do
      links = Ash.read!(BacklogItemProject, actor: member)

      ours =
        Enum.filter(links, &(&1.backlog_item_id in Enum.map(Map.values(t), fn i -> i.id end)))

      assert length(ours) == 3
      assert Enum.all?(ours, &(&1.project_id == mine.id))
    end
  end

  describe "unchanged roles" do
    test "admin, platform user and an agent key read every ticket, trail and claim", %{
      admin: admin,
      staff: staff,
      agent: agent,
      tickets: t
    } do
      for actor <- [admin, staff, agent] do
        {:ok, rows} = BacklogItem.list(actor: actor)
        assert ours(numbers(rows), t) == all_numbers(t)

        page = run_listing(:queue, %{limit: 200}, actor)
        assert MapSet.subset?(number_set(t, [{:other, :live}, {:none, :live}]), row_numbers(page))

        assert {:ok, _} = BacklogItem.by_number(t[{:none, :live}].number, actor: actor)

        assert {:ok, [_ | _]} =
                 BacklogActivity.for_number(t[{:other, :live}].number, actor: actor)

        assert {:ok, [_, _]} = BacklogClaim.for_item(t[{:none, :live}].id, actor: actor)
      end
    end

    test "an agent key claims a ticket with no mission, as before", %{agent: agent, tickets: t} do
      assert {:ok, %{"status" => "ok", "forked" => true}} =
               run_claim(
                 :claim,
                 %{number: t[{:none, :live}].number, agent: "ops_agent", host: "server4"},
                 agent
               )
    end
  end
end

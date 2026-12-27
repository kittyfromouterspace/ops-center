defmodule OpsCenter.Planning.BacklogLifecycleTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Planning.BacklogActivity
  alias OpsCenter.Planning.BacklogItem

  @admin %{platform_role: :admin, id: "11111111-1111-1111-1111-111111111111"}

  defp open_item(number) do
    {:ok, item} =
      OpsCenter.Factory.create_ticket(%{number: number, title: "t", impact: 3, complexity: 2},
        actor: @admin
      )

    item
  end

  defp activities(item) do
    {:ok, rows} = BacklogActivity.for_item(item.id, authorize?: false)
    rows
  end

  describe "create logs a :filed activity" do
    test "with the actor" do
      item = open_item("B-800")
      assert [%{action: :filed, actor_id: actor_id}] = activities(item)
      assert actor_id == @admin.id
    end
  end

  describe "ship/2" do
    test "flips status, requires + stores the narrative, appends one :shipped row" do
      item = open_item("B-801")

      {:ok, shipped} =
        BacklogItem.ship(item, %{summary: "Shipped via X, commit abc123"}, actor: @admin)

      assert shipped.status == :shipped

      acts = activities(item)
      assert [%{action: :shipped, summary: "Shipped via X, commit abc123"} | _] = acts
      assert Enum.count(acts, &(&1.action == :shipped)) == 1
    end

    test "rejects a ship with no narrative summary" do
      item = open_item("B-802")
      assert {:error, _} = BacklogItem.ship(item, %{}, actor: @admin)
    end
  end

  describe "supersede/2" do
    test "sets superseded_by, stays out of :shipped, records target in metadata" do
      item = open_item("B-803")

      {:ok, sup} =
        BacklogItem.supersede(item, %{superseded_by: "B-810", summary: "replaced"}, actor: @admin)

      assert sup.status == :superseded
      assert sup.superseded_by == "B-810"

      # Still appears in the active queue until its superseder ships.
      {:ok, active} = BacklogItem.active(actor: @admin)
      assert "B-803" in Enum.map(active, & &1.number)

      assert [%{action: :superseded, metadata: %{"superseded_by" => "B-810"}} | _] =
               activities(item)
    end
  end

  describe "defer + reopen" do
    test "transition status and each log an activity" do
      item = open_item("B-804")

      {:ok, deferred} = BacklogItem.defer(item, %{summary: "parked"}, actor: @admin)
      assert deferred.status == :deferred

      {:ok, reopened} = BacklogItem.reopen(deferred, %{summary: "back on"}, actor: @admin)
      assert reopened.status == :open

      verbs = item |> activities() |> Enum.map(& &1.action)
      assert :reopened in verbs
      assert :deferred in verbs
    end
  end

  describe "comment/2" do
    test "logs a note without changing status" do
      item = open_item("B-805")
      {:ok, same} = BacklogItem.comment(item, %{summary: "just a note"}, actor: @admin)

      assert same.status == :open
      assert [%{action: :commented, summary: "just a note"} | _] = activities(item)
    end
  end

  describe "activity immutability" do
    test "exposes no update or destroy action" do
      action_names = BacklogActivity |> Ash.Resource.Info.actions() |> Enum.map(& &1.name)
      refute :update in action_names
      refute :destroy in action_names
    end
  end
end

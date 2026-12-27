defmodule OpsCenter.Planning.BacklogItemTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Planning.BacklogItem

  # The markdown parse/3 suite died with the markdown import/export
  # subsystem in B-4728; tickets are DB-native now.

  describe "upsert/2 (idempotency)" do
    test "re-importing the same number replaces, never duplicates" do
      attrs = %{
        number: "B-287",
        slug: "planning-domain-backlog-item",
        title: "Planning domain + BacklogItem resource",
        impact: 4,
        complexity: 3,
        status: :open,
        repo: "ops_center",
        body: "Body text here."
      }

      {:ok, first} = BacklogItem.upsert(attrs.number, attrs, authorize?: false)

      {:ok, second} =
        BacklogItem.upsert(attrs.number, %{attrs | title: "Edited"}, authorize?: false)

      assert first.id == second.id
      assert second.title == "Edited"

      {:ok, all} = BacklogItem.list(authorize?: false)
      assert Enum.count(all, &(&1.number == "B-287")) == 1
    end
  end

  describe "active/history queries" do
    setup do
      {:ok, _} =
        OpsCenter.Factory.create_ticket(
          %{number: "B-900", title: "open hi", impact: 5, complexity: 2, status: :open},
          authorize?: false
        )

      {:ok, _} =
        OpsCenter.Factory.create_ticket(
          %{number: "B-901", title: "open lo", impact: 3, complexity: 4, status: :open},
          authorize?: false
        )

      {:ok, _} =
        OpsCenter.Factory.create_ticket(
          %{number: "B-902", title: "shipped", impact: 4, complexity: 1, status: :shipped},
          authorize?: false
        )

      :ok
    end

    defp index_of(list, elem), do: Enum.find_index(list, &(&1 == elem))

    test "active excludes shipped and sorts by leverage (impact desc, complexity asc)" do
      {:ok, items} = BacklogItem.active(authorize?: false)
      numbers = Enum.map(items, & &1.number)

      refute "B-902" in numbers
      # Leverage: B-900 (I=5) outranks B-901 (I=3) regardless of other rows.
      assert index_of(numbers, "B-900") < index_of(numbers, "B-901")
    end

    test "history returns only shipped" do
      {:ok, items} = BacklogItem.history(authorize?: false)
      numbers = Enum.map(items, & &1.number)

      assert "B-902" in numbers
      refute "B-900" in numbers
    end
  end

  describe "role-gated policy (decision #3)" do
    test "admin may write, user may read but not write" do
      admin = %{platform_role: :admin}
      user = %{platform_role: :user}

      assert {:ok, item} =
               OpsCenter.Factory.create_ticket(%{number: "B-950", title: "t"}, actor: admin)

      assert {:ok, _} = BacklogItem.by_number("B-950", actor: user)
      assert {:error, _} = BacklogItem.update(item, %{title: "nope"}, actor: user)
    end
  end
end

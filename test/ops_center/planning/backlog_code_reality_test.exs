defmodule OpsCenter.Planning.BacklogCodeRealityTest do
  @moduledoc """
  B-747 — the code-reality dimension.

  The point of the field is that a ticket records what the CODE does, not only
  what was observed. The point of the stamp is that the claim carries an
  honest date: the failure mode being designed against is a confident,
  months-old assertion that some mechanism does not exist, acted on without
  re-reading.

  So the tests that matter are the ones about the DATE — that it cannot be
  supplied, cannot be faked, and cannot be silently refreshed by unrelated
  edits.
  """
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Planning.BacklogItem

  @admin %{
    platform_role: :admin,
    id: "11111111-1111-1111-1111-111111111111",
    email: "admin@example.org"
  }

  defp create!(attrs) do
    {:ok, item} =
      OpsCenter.Factory.create_ticket(
        Map.merge(
          %{
            number: "B-#{System.unique_integer([:positive])}",
            title: "t",
            impact: 3,
            complexity: 2
          },
          attrs
        ),
        actor: @admin
      )

    item
  end

  describe "recording the claim" do
    test "code_reality is stored" do
      item =
        create!(%{code_reality: "Read Reconciler.Loop — build_in_flight only computed on :down"})

      assert item.code_reality =~ "build_in_flight"
    end

    test "a ticket without code_reality is still valid — the field is not mandatory" do
      # Making it required would just produce empty ceremony; the tool
      # description asks for it, and an honest "did not look" belongs in the
      # field rather than being enforced by a NOT NULL.
      item = create!(%{})

      assert is_nil(item.code_reality)
      assert is_nil(item.code_reality_checked_at)
    end
  end

  describe "the stamp is system-owned" do
    test "writing code_reality stamps checked_at automatically" do
      item = create!(%{code_reality: "no such module"})

      assert %DateTime{} = item.code_reality_checked_at
      assert DateTime.diff(DateTime.utc_now(), item.code_reality_checked_at) < 5
    end

    test "a caller-supplied checked_at is REJECTED — the date cannot be faked" do
      # The whole value of the field is that the date is trustworthy. If a
      # caller could set it, a stale reading could be dressed up as fresh.
      #
      # The attribute is not in any accept list, so Ash refuses the input
      # outright rather than silently dropping it — a louder guarantee than
      # ignoring it, and it means a caller trying to backdate gets an error
      # instead of a false success.
      backdated = DateTime.shift(DateTime.utc_now(), day: -365)

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               OpsCenter.Factory.create_ticket(
                 %{
                   number: "B-#{System.unique_integer([:positive])}",
                   title: "t",
                   impact: 3,
                   complexity: 2,
                   code_reality: "checked",
                   code_reality_checked_at: backdated
                 },
                 actor: @admin
               )

      assert Enum.any?(
               errors,
               &match?(%Ash.Error.Invalid.NoSuchInput{input: :code_reality_checked_at}, &1)
             )
    end

    test "re-stating code_reality re-dates it" do
      item = create!(%{code_reality: "first reading"})
      first = item.code_reality_checked_at

      Process.sleep(10)
      {:ok, updated} = BacklogItem.update(item, %{code_reality: "second reading"}, actor: @admin)

      assert DateTime.after?(updated.code_reality_checked_at, first)
    end

    test "clearing code_reality clears the stamp — a date with no claim is worse than none" do
      item = create!(%{code_reality: "something"})
      assert item.code_reality_checked_at

      {:ok, updated} = BacklogItem.update(item, %{code_reality: nil}, actor: @admin)

      assert is_nil(updated.code_reality)
      assert is_nil(updated.code_reality_checked_at)
    end

    test "a blank string counts as cleared, not as a fresh reading" do
      item = create!(%{code_reality: "something"})

      {:ok, updated} = BacklogItem.update(item, %{code_reality: ""}, actor: @admin)

      assert is_nil(updated.code_reality_checked_at)
    end
  end

  describe "unrelated edits must NOT refresh the date" do
    setup do
      item = create!(%{code_reality: "read on day one"})
      # Simulate an old reading.
      {:ok, aged} =
        item
        |> Ash.Changeset.for_update(:update, %{}, actor: @admin)
        |> Ash.Changeset.force_change_attribute(
          :code_reality_checked_at,
          DateTime.shift(DateTime.utc_now(), day: -90)
        )
        |> Ash.update()

      {:ok, item: aged, was: aged.code_reality_checked_at}
    end

    test "retitling leaves the date alone", %{item: item, was: was} do
      {:ok, updated} = BacklogItem.update(item, %{title: "new title"}, actor: @admin)

      assert DateTime.compare(updated.code_reality_checked_at, was) == :eq
    end

    test "editing the body leaves the date alone", %{item: item, was: was} do
      # Appending an observation says nothing about whether the code was
      # re-read. Refreshing the date here would make a 90-day-old reading look
      # current — the exact failure this field exists to prevent.
      {:ok, updated} = BacklogItem.update(item, %{body: "more observation"}, actor: @admin)

      assert DateTime.compare(updated.code_reality_checked_at, was) == :eq
    end

    test "changing status leaves the date alone", %{item: item, was: was} do
      {:ok, updated} = BacklogItem.update(item, %{status: :partial}, actor: @admin)

      assert DateTime.compare(updated.code_reality_checked_at, was) == :eq
    end

    test "the stale claim survives intact so it can be judged on its age", %{item: item} do
      {:ok, updated} = BacklogItem.update(item, %{title: "t2"}, actor: @admin)

      assert updated.code_reality == "read on day one"
      assert DateTime.diff(DateTime.utc_now(), updated.code_reality_checked_at, :day) >= 89
    end
  end

  describe "upsert" do
    test "an upsert that rewrites code_reality also refreshes the stamp" do
      # upsert_fields must carry code_reality_checked_at, or a conflicting
      # upsert writes a NEW claim while leaving the OLD date — a fresh reading
      # wearing a stale timestamp.
      number = "B-#{System.unique_integer([:positive])}"

      {:ok, first} =
        BacklogItem.upsert(number, %{title: "t", impact: 3, complexity: 2, code_reality: "v1"}, actor: @admin)

      Process.sleep(10)

      {:ok, second} =
        BacklogItem.upsert(number, %{title: "t", impact: 3, complexity: 2, code_reality: "v2"}, actor: @admin)

      assert second.code_reality == "v2"

      assert DateTime.after?(second.code_reality_checked_at, first.code_reality_checked_at)
    end
  end
end

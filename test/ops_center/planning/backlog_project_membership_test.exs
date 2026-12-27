defmodule OpsCenter.Planning.BacklogProjectMembershipTest do
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Factory
  alias OpsCenter.Planning.BacklogItem

  defp slugs(item) do
    {:ok, loaded} = Ash.load(item, :projects, authorize?: false)
    loaded.projects |> Enum.map(& &1.slug) |> Enum.sort()
  end

  setup do
    mm = Factory.create!(:project, %{slug: "example_app"})
    oc = Factory.create!(:project, %{slug: "ops_center"})
    %{example_app: mm, ops_center: oc}
  end

  test "links a ticket to a single product by slug" do
    {:ok, item} =
      Factory.create_ticket(
        %{number: "B-600", title: "t", project_slugs: ["example_app"]},
        authorize?: false
      )

    assert slugs(item) == ["example_app"]
  end

  test "a cross-project ticket carries multiple links" do
    {:ok, item} =
      Factory.create_ticket(
        %{number: "B-601", title: "epic", project_slugs: ["example_app", "ops_center"]},
        authorize?: false
      )

    assert slugs(item) == ["example_app", "ops_center"]
  end

  test "an unknown slug is a graceful no-op (no link, no error)" do
    {:ok, item} =
      Factory.create_ticket(
        %{number: "B-602", title: "t", project_slugs: ["example_app", "does-not-exist"]},
        authorize?: false
      )

    assert slugs(item) == ["example_app"]
  end

  test "update without project_slugs leaves membership untouched" do
    {:ok, item} =
      Factory.create_ticket(
        %{number: "B-603", title: "t", project_slugs: ["example_app"]},
        authorize?: false
      )

    {:ok, updated} = BacklogItem.update(item, %{title: "renamed"}, authorize?: false)

    assert updated.title == "renamed"
    assert slugs(updated) == ["example_app"]
  end

  test "update with project_slugs replaces membership" do
    {:ok, item} =
      Factory.create_ticket(
        %{number: "B-604", title: "t", project_slugs: ["example_app"]},
        authorize?: false
      )

    {:ok, updated} =
      BacklogItem.update(item, %{project_slugs: ["ops_center"]}, authorize?: false)

    assert slugs(updated) == ["ops_center"]
  end

  describe "by_project + search filter on membership" do
    setup do
      {:ok, _} =
        Factory.create_ticket(
          %{number: "B-610", title: "mm ticket", project_slugs: ["example_app"]},
          authorize?: false
        )

      {:ok, _} =
        Factory.create_ticket(
          %{number: "B-611", title: "oc ticket", project_slugs: ["ops_center"]},
          authorize?: false
        )

      :ok
    end

    test "by_project returns only tickets linked to that product" do
      {:ok, hits} = BacklogItem.by_project("example_app", authorize?: false)
      assert Enum.map(hits, & &1.number) == ["B-610"]
    end

    test "search project facet matches membership" do
      {:ok, hits} = BacklogItem.search(%{project: "ops_center"}, authorize?: false)
      assert Enum.map(hits, & &1.number) == ["B-611"]
    end
  end

  test "family facet (renamed from project) filters search" do
    {:ok, _} =
      Factory.create_ticket(%{number: "B-620", title: "t", family: "planning-store"},
        authorize?: false
      )

    {:ok, hits} = BacklogItem.search(%{family: "planning-store"}, authorize?: false)
    assert Enum.map(hits, & &1.number) == ["B-620"]
  end
end

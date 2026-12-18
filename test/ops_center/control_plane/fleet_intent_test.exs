defmodule OpsCenter.ControlPlane.FleetIntentTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ControlPlane.FleetIntent
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Factory

  defp slug, do: "fi-#{System.unique_integer([:positive])}"

  defp project(attrs), do: Factory.create!(:project, Map.merge(%{slug: slug()}, attrs))

  # example_app's real shape: five role-specs, one of which fans over two
  # servers. Six nodes — the number CLUSTER_NODES got wrong as 8.
  defp example_app_composition do
    [
      %{"name" => "default", "role" => "web", "servers" => ["server4", "server5"]},
      %{
        "name" => "ingest",
        "role" => "ingest",
        "servers" => ["server4"],
        "sidecar_path" => "/dev/zvol/rpool/scratch/ingest"
      },
      %{
        "name" => "build",
        "role" => "build",
        "servers" => ["server7"],
        "sidecar_path" => "/dev/zvol/rpool/scratch/build"
      },
      %{
        "name" => "parse",
        "role" => "parse",
        "servers" => ["server7"],
        "sidecar_path" => "/dev/zvol/rpool/scratch/parse"
      },
      %{
        "name" => "compute",
        "role" => "parse",
        "servers" => ["server6"],
        "sidecar_path" => "/dev/zvol/rpool/scratch/compute",
        "version_pinned" => true
      }
    ]
  end

  defp placement!(project, server, name, attrs \\ %{}) do
    Placement.upsert!(
      Map.merge(%{project_id: project.id, server_name: server, name: name}, attrs),
      authorize?: false
    )
  end

  describe "expected_node_count" do
    test "counts the composition, one node per (role-spec, server)" do
      p = project(%{composition: example_app_composition()})

      assert {:ok, view} = FleetIntent.for_slug(p.slug)
      assert view.expected_node_count == 6
      assert view.source == :composition
    end

    test "is INTENT — a materialized placement the composition does not want never inflates it" do
      p = project(%{composition: example_app_composition()})

      # The CLUSTER_NODES defect, reproduced: two stale rows on server6.
      placement!(p, "server6", "compute")
      placement!(p, "server6", "compute-old")
      placement!(p, "server6", "compute-older")

      assert {:ok, view} = FleetIntent.for_slug(p.slug)
      assert view.expected_node_count == 6
      assert view.materialized.count == 3
      refute view.materialized.consistent?
      assert view.materialized.extra == ["server6/compute-old", "server6/compute-older"]
    end

    test "is INTENT — a node ops_center wants but has not materialized still counts" do
      p = project(%{composition: example_app_composition()})

      assert {:ok, view} = FleetIntent.for_slug(p.slug)
      assert view.expected_node_count == 6
      assert view.materialized.count == 0
      assert "server4/default" in view.materialized.missing
    end
  end

  describe "refusing rather than answering zero" do
    test "a project with no composition and no replica_servers is :no_intent, NOT a count of 0" do
      p = project(%{composition: []})

      assert FleetIntent.for_slug(p.slug) == {:error, :no_intent}
    end

    test "an unknown slug is :not_found" do
      assert FleetIntent.for_slug("nope-#{System.unique_integer([:positive])}") ==
               {:error, :not_found}
    end
  end

  describe "placement detail" do
    test "reports scratch per placement, so a caller can tell where heavy work may run" do
      p = project(%{composition: example_app_composition()})

      assert {:ok, view} = FleetIntent.for_slug(p.slug)

      by_key = Map.new(view.placements, &{"#{&1.server}/#{&1.name}", &1})

      # web has no sidecar — this asymmetry is what stranded sg's reparse.
      refute by_key["server4/default"].scratch?
      refute by_key["server5/default"].scratch?

      assert by_key["server4/ingest"].scratch?
      assert by_key["server6/compute"].scratch?
      assert by_key["server7/build"].scratch?
      assert by_key["server7/parse"].scratch?
    end

    test "carries version_pinned and role from the role-spec" do
      p = project(%{composition: example_app_composition()})

      assert {:ok, view} = FleetIntent.for_slug(p.slug)
      compute = Enum.find(view.placements, &(&1.name == "compute"))

      assert compute.version_pinned
      assert compute.role == "parse"
      assert compute.server == "server6"
    end

    test "placements are sorted by {server, name} so the payload is stable across calls" do
      p = project(%{composition: example_app_composition()})

      assert {:ok, view} = FleetIntent.for_slug(p.slug)
      keys = Enum.map(view.placements, &{&1.server, &1.name})

      assert keys == Enum.sort(keys)
    end
  end
end

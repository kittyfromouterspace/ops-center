defmodule OpsCenter.ControlPlane.CompositionTest do
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ControlPlane.Composition
  alias OpsCenter.Domain.Placement
  alias OpsCenter.Factory

  defp slug, do: "c-#{System.unique_integer([:positive])}"

  defp project(composition), do: Factory.create!(:project, %{slug: slug(), composition: composition})

  describe "expand/1" do
    test "no composition → []" do
      assert Composition.expand(project([])) == []
    end

    test "fans a role-spec out over its servers, one desired placement per (server, name)" do
      p =
        project([
          %{"name" => "web", "role" => "web", "servers" => ["server4", "server5"]}
        ])

      desired = Composition.expand(p)
      assert length(desired) == 2
      assert desired |> Enum.map(& &1.server_name) |> Enum.sort() == ["server4", "server5"]

      assert Enum.all?(desired, fn d ->
               d.project_id == p.id and d.name == "web" and d.role == "web"
             end)
    end

    test "a minimal spec leaves override fields nil, with version_pinned=false / config=%{}" do
      p = project([%{"name" => "web", "role" => "web", "servers" => ["server5"]}])

      [d] = Composition.expand(p)
      assert d.cpu_units == nil
      assert d.memory_mb == nil
      assert d.desired_version == nil
      assert d.version_pinned == false
      assert d.config == %{}
    end

    test "carries the full override surface from the spec" do
      p =
        project([
          %{
            "name" => "ingest",
            "role" => "ingest",
            "servers" => ["server4"],
            "caps" => ["parse"],
            "cpu_units" => 4,
            "memory_mb" => 16_384,
            "disk_size_mb" => 20_480,
            "sidecar_path" => "/dev/zvol/rpool/scratch/x",
            "desired_version" => "pinned_hash",
            "version_pinned" => true,
            "config" => %{"FOO" => "bar"}
          }
        ])

      [d] = Composition.expand(p)
      assert d.caps == ["parse"]
      assert d.cpu_units == 4
      assert d.memory_mb == 16_384
      assert d.disk_size_mb == 20_480
      assert d.sidecar_path == "/dev/zvol/rpool/scratch/x"
      assert d.desired_version == "pinned_hash"
      assert d.version_pinned == true
      assert d.config == %{"FOO" => "bar"}
    end

    test "skips a malformed spec (missing servers) rather than crashing" do
      p =
        project([
          %{"name" => "web", "role" => "web", "servers" => ["server5"]},
          %{"name" => "broken", "role" => "x"}
        ])

      desired = Composition.expand(p)
      assert length(desired) == 1
      assert hd(desired).name == "web"
    end
  end

  describe "plan/1 (project → diff against existing placements)" do
    test "all desired placements are :create when none exist" do
      p =
        project([
          %{"name" => "web", "role" => "web", "servers" => ["server4", "server5"]}
        ])

      plan = Composition.plan(p)
      assert length(plan.create) == 2
      assert plan.update == []
      assert plan.remove == []
    end

    test "a composition that mirrors existing placements plans an empty diff" do
      p = project([%{"name" => "web", "role" => "web", "servers" => ["server5"]}])

      # materialise it, then re-plan → nothing to do.
      Composition.apply_plan(p)
      plan = Composition.plan(p)

      assert plan == %{create: [], update: [], remove: []}
    end

    test "a changed override field shows up as :update (not create/remove)" do
      p =
        project([%{"name" => "web", "role" => "web", "servers" => ["server5"], "cpu_units" => 2}])

      Composition.apply_plan(p)

      # bump the spec's cpu_units; identity key {server5, web} is unchanged.
      p2 = Ash.load!(p, [], authorize?: false)

      p2 =
        p2
        |> Ash.Changeset.for_update(
          :update,
          %{
            composition: [
              %{"name" => "web", "role" => "web", "servers" => ["server5"], "cpu_units" => 8}
            ]
          },
          authorize?: false
        )
        |> Ash.update!(authorize?: false)

      plan = Composition.plan(p2)
      assert plan.create == []
      assert plan.remove == []
      assert [%{cpu_units: 8, server_name: "server5", name: "web"}] = plan.update
    end

    test "an existing placement no longer in the composition is :remove" do
      p = project([%{"name" => "web", "role" => "web", "servers" => ["server4", "server5"]}])
      Composition.apply_plan(p)

      # drop server4 from the composition.
      p2 =
        p
        |> Ash.Changeset.for_update(
          :update,
          %{composition: [%{"name" => "web", "role" => "web", "servers" => ["server5"]}]},
          authorize?: false
        )
        |> Ash.update!(authorize?: false)

      plan = Composition.plan(p2)
      assert plan.create == []
      assert plan.update == []
      assert [%Placement{server_name: "server4", name: "web"}] = plan.remove
    end
  end

  describe "apply_plan/2 (inert until called)" do
    test "creates the desired placement rows and is idempotent" do
      p =
        project([
          %{"name" => "web", "role" => "web", "servers" => ["server4", "server5"]},
          %{
            "name" => "ingest",
            "role" => "ingest",
            "servers" => ["server4"],
            "version_pinned" => true
          }
        ])

      assert %{created: 3, updated: 0, removed: 0} = Composition.apply_plan(p)

      {:ok, rows} = Placement.for_project(p.id, authorize?: false)
      assert length(rows) == 3

      # second apply over a converged composition is a no-op.
      assert %{created: 0, updated: 0, removed: 0} = Composition.apply_plan(p)
    end

    test "destroys placement rows dropped from the composition" do
      p = project([%{"name" => "web", "role" => "web", "servers" => ["server4", "server5"]}])
      Composition.apply_plan(p)

      p2 =
        p
        |> Ash.Changeset.for_update(
          :update,
          %{composition: [%{"name" => "web", "role" => "web", "servers" => ["server5"]}]},
          authorize?: false
        )
        |> Ash.update!(authorize?: false)

      assert %{created: 0, updated: 0, removed: 1} = Composition.apply_plan(p2)

      {:ok, rows} = Placement.for_project(p2.id, authorize?: false)
      assert Enum.map(rows, & &1.server_name) == ["server5"]
    end
  end
end

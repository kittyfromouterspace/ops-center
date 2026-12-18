defmodule OpsCenter.ControlPlane.Convergers.PlacementOrphanTest do
  @moduledoc """
  B-1011: `Composition.apply_plan/2` was correct, tested, and unreachable — the
  tests proved the function worked, not that anything called it. So this file
  asserts BOTH: the pure gates, and that the reaper is actually wired into the
  supervision tree. That second assertion is the whole point of the ticket.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.Convergers.PlacementOrphan

  describe "vm_belongs?/3 — the naming gate" do
    test "a default placement matches only <slug>-<hash12>, never a named sibling" do
      assert PlacementOrphan.vm_belongs?("example-app-9a4912d55e7e", "example-app", "default")

      # The trap: a bare prefix test would match this, make every orphan look
      # backed, and silently disable the reaper.
      refute PlacementOrphan.vm_belongs?(
               "example-app-build-9a4912d55e7e",
               "example-app",
               "default"
             )

      refute PlacementOrphan.vm_belongs?(
               "example-app-ingest-f56f391f120c",
               "example-app",
               "default"
             )
    end

    test "a named placement matches its own prefix only" do
      assert PlacementOrphan.vm_belongs?("example-app-build-9a4912d55e7e", "example-app", "build")
      refute PlacementOrphan.vm_belongs?("example-app-parse-9a4912d55e7e", "example-app", "build")
      refute PlacementOrphan.vm_belongs?("example-app-9a4912d55e7e", "example-app", "build")
    end

    test "a different project never matches" do
      refute PlacementOrphan.vm_belongs?("blog-ef626c8ab9c3", "example-app", "default")
    end
  end

  describe "confirm_orphans/5 — the safety gates" do
    setup do
      project = %{id: Ecto.UUID.generate(), slug: "example_app"}

      # The real 2026-08-08 shape: build+parse moved server6 -> server7, the old
      # rows stayed behind, and server6 runs only the `compute` VM.
      removals = [
        %{id: Ecto.UUID.generate(), server_name: "server6", name: "build"},
        %{id: Ecto.UUID.generate(), server_name: "server6", name: "parse"}
      ]

      existing = removals ++ [%{id: Ecto.UUID.generate()}, %{id: Ecto.UUID.generate()}]

      %{project: project, removals: removals, existing: existing}
    end

    test "reaps orphan rows on a covered server with no backing VM", ctx do
      covered = MapSet.new(["server6"])
      running = %{"server6" => ["example-app-compute-9a4912d55e7e"]}

      got =
        PlacementOrphan.confirm_orphans(ctx.removals, ctx.project, covered, running, ctx.existing)

      assert got |> Enum.map(& &1.name) |> Enum.sort() == ["build", "parse"]
      assert Enum.all?(got, &(&1.server_name == "server6"))
      assert Enum.all?(got, &(&1.project_slug == "example_app"))
    end

    test "NEVER reaps a row whose VM is still running — the row is not an orphan", ctx do
      covered = MapSet.new(["server6"])
      running = %{"server6" => ["example-app-build-9a4912d55e7e"]}

      got =
        PlacementOrphan.confirm_orphans(ctx.removals, ctx.project, covered, running, ctx.existing)

      assert Enum.map(got, & &1.name) == ["parse"]
    end

    test "an unreachable server is never assumed empty", ctx do
      # server6 absent from `covered` — we could not look, so we do not act.
      got =
        PlacementOrphan.confirm_orphans(
          ctx.removals,
          ctx.project,
          MapSet.new(),
          %{},
          ctx.existing
        )

      assert got == []
    end

    test "refuses to empty the placement set", ctx do
      # Every existing row is proposed for removal (e.g. a composition that failed
      # to expand). Removing them all would delete the project's whole placement
      # set; the guard must refuse wholesale.
      covered = MapSet.new(["server6"])

      got =
        PlacementOrphan.confirm_orphans(ctx.removals, ctx.project, covered, %{}, ctx.removals)

      assert got == []
    end
  end

  describe "reachability — the actual defect B-1011 is about" do
    test "the converger is registered in the supervision tree" do
      # apply_plan/2 was correct and tested for months while nothing called it.
      # A passing unit test for the pure gates above would have looked identical
      # in that world, so assert the wiring itself.
      children = OpsCenter.Application.converger_specs()

      assert Enum.any?(children, fn spec ->
               match?(
                 %{start: {_, _, [[converger: PlacementOrphan]]}},
                 spec
               )
             end),
             "PlacementOrphan is not registered with a Converger Runner — the reaper " <>
               "is unreachable, which is exactly the B-1011 defect"
    end

    test "it ships shadow-first" do
      assert PlacementOrphan.mode() in [:shadow, :disabled, :authoritative]

      assert Application.get_env(:ops_center, :placement_orphan_converger_mode, :shadow) ==
               :shadow,
             "must default to :shadow — removing a placement changes CLUSTER_NODES, " <>
               "which triggers an apply_config restart of every replica of the project"
    end
  end
end

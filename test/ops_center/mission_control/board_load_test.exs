defmodule OpsCenter.MissionControl.BoardLoadTest do
  @moduledoc """
  B-2495 (b): Board.load against real rows. An open swap attempt older than
  6 h is an orphan (B-2488: swap outcomes are unreliable), not live work.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Factory
  alias OpsCenter.MissionControl.Board

  defp open_swap!(project, server, started_at) do
    swap =
      SwapAttempt
      |> Ash.Changeset.for_create(
        :start,
        %{
          project_id: project.id,
          server_id: server.id,
          target_version: "newhash",
          target_config_hash: "cfg",
          previous_version: "oldhash"
        },
        authorize?: false
      )
      |> Ash.create!()

    OpsCenter.Repo.query!("UPDATE swap_attempts SET started_at = $1 WHERE id = $2", [
      started_at,
      Ecto.UUID.dump!(swap.id)
    ])

    swap
  end

  test "open swaps: a recent one is live work, one open for over 6 h is not" do
    admin = Factory.create!(:admin)
    server = Factory.create!(:server)
    live = Factory.create!(:project)
    orphan = Factory.create!(:project)
    now = DateTime.utc_now()

    open_swap!(live, server, DateTime.shift(now, minute: -10))
    open_swap!(orphan, server, DateTime.shift(now, hour: -7))

    raw = Board.load(admin, now)

    assert Enum.map(raw.swaps_open, & &1.project) == [live.slug]
  end

  test "the fleet map leaves out offline (decommissioned) servers with no replicas" do
    admin = Factory.create!(:admin)
    live = Factory.create!(:server, %{name: "fleet-live-#{System.unique_integer([:positive])}"})

    gone =
      Factory.create!(:server, %{
        name: "fleet-gone-#{System.unique_integer([:positive])}",
        status: :offline
      })

    names = admin |> Board.load() |> Board.assemble() |> Map.fetch!(:fleet) |> Enum.map(& &1.name)

    assert live.name in names
    refute gone.name in names
  end

  describe "builds come from BuildQueue (regression, 2026-11-08)" do
    # Running builds live in BuildQueue; a BuildArtifact only appears once a
    # build finishes, so reading artifacts showed "No builds running" while
    # ops_center d3c3948 was building at step toolchain.
    defp queue!(project, status, attrs) do
      Ash.Seed.seed!(
        OpsCenter.Domain.BuildQueue,
        Map.merge(
          %{
            project_id: project.id,
            source_ref: "d3c3948758d2abcdef",
            source_branch: "main",
            status: status
          },
          attrs
        )
      )
    end

    test "queued and building rows show, with the step; no BuildArtifact needed" do
      admin = Factory.create!(:admin)
      # one pending build per project (BuildQueue's partial unique index)
      p1 = Factory.create!(:project)
      p2 = Factory.create!(:project)
      queue!(p1, :building, %{current_step: "toolchain"})
      queue!(p2, :queued, %{})

      raw = Board.load(admin)

      assert raw.builds_rolling |> Enum.map(&{&1.project, &1.status, &1.step}) |> Enum.sort() ==
               Enum.sort([{p1.slug, "building", "toolchain"}, {p2.slug, "queued", nil}])

      assert Enum.all?(raw.builds_rolling, &(&1.source_ref == "d3c3948758d2"))
    end

    test "a build that failed before producing an artifact is in the failed list, with its error" do
      admin = Factory.create!(:admin)
      p = Factory.create!(:project)

      queue!(p, :failed, %{
        error_message: "reaped: orphaned: claiming builder not among live replicas",
        finished_at: DateTime.utc_now()
      })

      queue!(p, :done, %{})

      assert [%{project: slug, error: "reaped: orphaned" <> _}] = Board.load(admin).failed_builds
      assert slug == p.slug
    end

    test "terminal queue rows and BuildArtifact rows never show as in-progress" do
      admin = Factory.create!(:admin)
      p1 = Factory.create!(:project)
      p2 = Factory.create!(:project)

      queue!(p1, :done, %{finished_at: DateTime.utc_now()})
      queue!(p2, :cancelled, %{})

      # Even a stray pending/building artifact (pre-fix data source) must not
      # surface as a build in progress.
      Ash.Seed.seed!(OpsCenter.Domain.BuildArtifact, %{
        project_id: p1.id,
        artifact_hash: "deadbeef" <> "0123456789abcdef",
        source_ref: "d3c3948758d2abcdef",
        status: :pending
      })

      assert Board.load(admin).builds_rolling == []
    end
  end
end

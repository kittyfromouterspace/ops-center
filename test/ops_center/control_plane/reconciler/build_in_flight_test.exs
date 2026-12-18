defmodule OpsCenter.ControlPlane.Reconciler.BuildInFlightTest do
  @moduledoc """
  B-1209: the quiesce guard's INPUT. The decider (given `build_in_flight: true`,
  hold the swap) was always covered; whether the flag is ever `true` during a
  real build was not. The old 300 s `updated_at` window called a build that was
  quiet mid-step "not running", and build_agent self-deployed over it.
  """
  use OpsCenter.DataCase, async: false

  import Ecto.Query

  alias OpsCenter.ControlPlane.Reconciler.Loop
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.StaleBuildReaper

  test "a build 20 minutes into one quiet step is still in flight" do
    # The 2026-08-21 shape: claimed 20 min ago, no row write since.
    building!(claimed_ago: 20 * 60, updated_ago: 20 * 60)

    assert Loop.build_in_flight?()
  end

  test "a build past the reaper's age bound does not hold the swap" do
    over = StaleBuildReaper.stale_after_seconds() + 60
    building!(claimed_ago: over, updated_ago: over)

    refute Loop.build_in_flight?()
  end

  test "no building rows means nothing to wait for" do
    refute Loop.build_in_flight?()
  end

  defp building!(opts) do
    project = Factory.create!(:project)

    row =
      BuildQueue
      |> Ash.Changeset.for_create(
        :enqueue,
        %{project_id: project.id, source_ref: "sha#{System.unique_integer([:positive])}"},
        authorize?: false
      )
      |> Ash.create!()
      |> Ash.Changeset.for_update(:claim, %{worker_node: "build_agent_abc123def456@1.2.3.4"}, authorize?: false)
      |> Ash.update!()

    now = DateTime.utc_now()

    OpsCenter.Repo.update_all(
      from(b in "build_queue", where: b.id == type(^row.id, :binary_id)),
      set: [
        claimed_at: DateTime.shift(now, second: -opts[:claimed_ago]),
        updated_at: DateTime.shift(now, second: -opts[:updated_ago])
      ]
    )

    row
  end
end

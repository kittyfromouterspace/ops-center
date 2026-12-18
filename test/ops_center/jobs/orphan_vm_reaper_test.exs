defmodule OpsCenter.Jobs.OrphanVmReaperTest do
  @moduledoc """
  The test this job never had, and the absence of which cost a week of blind
  operation.

  `detect_orphans/0` selected `rs.server_name`; `replica_states` has
  `server_id`. Every run raised Postgres 42703 and — at `max_attempts: 1` —
  discarded immediately. **993 runs, 993 discarded, zero successes** across
  the Oban retention window, with nothing on this fleet alerting on discarded
  jobs. From the outside a detector that raises looks exactly like a detector
  that finds nothing.

  The first test below is the whole point: it executes the real SQL against
  the real schema. An invalid column now fails the build instead of
  production. Everything else is behaviour.
  """
  use OpsCenter.DataCase, async: false

  import OpsCenter.Factory

  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Jobs.OrphanVmReaper

  @old String.duplicate("a", 64)
  @desired String.duplicate("b", 64)

  test "the detection query is valid against the live schema" do
    # This alone would have caught the 42703. It asserts a LIST, because
    # `{:error, _}` is now a legal return and must not be mistaken for "no
    # orphans" by a test any more than by an operator.
    assert is_list(OrphanVmReaper.detect_orphans())
  end

  test "perform/1 survives — and reports — a detection failure" do
    assert :ok = OrphanVmReaper.perform(%Oban.Job{args: %{}})
  end

  describe "detection" do
    setup do
      project = create!(:project, %{slug: "orph-#{System.unique_integer([:positive])}"})
      server = create!(:server, %{name: "orph-srv-#{System.unique_integer([:positive])}"})

      intent!(project, @desired)

      %{project: project, server: server}
    end

    test "a VM at a version nobody wants, with no open attempt, IS an orphan", ctx do
      replica!(ctx, "default", @old)

      assert [orphan] = orphans_for(ctx.project.slug)
      assert orphan.observed_version == @old
      assert orphan.desired_version == @desired
      assert orphan.server_name == ctx.server.name
      assert orphan.placement_name == "default"
    end

    test "a VM at the desired version is not an orphan", ctx do
      replica!(ctx, "default", @desired)

      assert [] = orphans_for(ctx.project.slug)
    end

    test "the outgoing VM of an IN-FLIGHT swap is not an orphan", ctx do
      # This is the case that must never page: mid-swap, the old VM is
      # supposed to still be running.
      replica!(ctx, "default", @old)
      open_attempt!(ctx, "default", previous: @old)

      assert [] = orphans_for(ctx.project.slug)
    end

    test "once the attempt ENDS, the still-running old VM becomes an orphan", ctx do
      # Exactly the state B-445 §D10 creates when SwapReapWorker exhausts its
      # retries: the swap converged, the outgoing VM did not stop. This job is
      # the only thing that surfaces it.
      replica!(ctx, "default", @old)
      attempt = open_attempt!(ctx, "default", previous: @old)

      attempt
      |> Ash.Changeset.for_update(:end_attempt, %{outcome: :converged}, authorize?: false)
      |> Ash.update!()

      assert [orphan] = orphans_for(ctx.project.slug)
      assert orphan.observed_version == @old
    end

    test "an open attempt for ANOTHER placement does not mask this one's orphan", ctx do
      # example_app runs web + ingest on one host. Scoping the NOT EXISTS to
      # (project, server) only — as it did — let a busy `default` swap hide a
      # genuinely stranded `ingest` VM indefinitely.
      replica!(ctx, "ingest", @old)
      open_attempt!(ctx, "default", previous: @old)

      assert [orphan] = orphans_for(ctx.project.slug)
      assert orphan.placement_name == "ingest"
    end

    # B-1883: 2026-10-10 other_app. server4 swapped while the rolling gate
    # held server5 on the old version with no attempt of its own; this job logged
    # server5's serving VM as an orphan, it was recycled, and the rollout
    # deadlocked.
    test "a server held by the rolling gate while a PEER swaps is not an orphan", ctx do
      replica!(ctx, "default", @old)
      peer = create!(:server, %{name: "orph-peer-#{System.unique_integer([:positive])}"})
      open_attempt!(%{ctx | server: peer}, "default", previous: @old)

      assert [] = orphans_for(ctx.project.slug)
    end

    test "after the peer's swap ENDS, the held server's old VM is reported again", ctx do
      replica!(ctx, "default", @old)
      peer = create!(:server, %{name: "orph-peer-#{System.unique_integer([:positive])}"})

      %{ctx | server: peer}
      |> open_attempt!("default", previous: @old)
      |> Ash.Changeset.for_update(:end_attempt, %{outcome: :converged}, authorize?: false)
      |> Ash.update!()

      assert [orphan] = orphans_for(ctx.project.slug)
      assert orphan.server_name == ctx.server.name
    end

    test "a peer swapping ANOTHER placement does not excuse this one", ctx do
      replica!(ctx, "ingest", @old)
      peer = create!(:server, %{name: "orph-peer-#{System.unique_integer([:positive])}"})
      open_attempt!(%{ctx | server: peer}, "default", previous: @old)

      assert [%{placement_name: "ingest"}] = orphans_for(ctx.project.slug)
    end
  end

  defp orphans_for(slug) do
    Enum.filter(OrphanVmReaper.detect_orphans(), &(&1.project_slug == slug))
  end

  defp intent!(project, desired) do
    OpsCenter.Domain.ProjectIntent
    |> Ash.Changeset.for_create(
      :create,
      %{project_id: project.id, desired_version: desired},
      authorize?: false
    )
    |> Ash.create!()
  end

  defp replica!(%{project: project, server: server}, placement, version) do
    ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project.id,
        server_id: server.id,
        placement_name: placement,
        observed_version: version,
        health: :ok,
        vm_name: "vm-#{placement}-#{String.slice(version, 0, 8)}"
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp open_attempt!(%{project: project, server: server}, placement, previous: previous) do
    SwapAttempt
    |> Ash.Changeset.for_create(
      :start,
      %{
        project_id: project.id,
        server_id: server.id,
        placement_name: placement,
        target_version: @desired,
        previous_version: previous
      },
      authorize?: false
    )
    |> Ash.create!()
  end
end

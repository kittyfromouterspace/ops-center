defmodule OpsCenter.Jobs.StaleBuildReaperTest do
  use OpsCenter.DataCase, async: false

  import Ecto.Query

  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.StaleBuildReaper
  alias OpsCenter.Repo

  describe "perform/1" do
    test "fails :building rows whose claim is older than the threshold" do
      project = Factory.create!(:project, %{slug: "reaper-#{System.unique_integer([:positive])}"})

      row =
        enqueue_and_claim!(
          project.id,
          "deadbeef" <> Integer.to_string(System.unique_integer([:positive]))
        )

      # Deliberately threshold-INDEPENDENT: 6 h is past any plausible value, so
      # this test keeps asserting the transition when the threshold moves (it has
      # moved five times). The boundary itself is pinned by the test below.
      backdate_claimed_at!(row.id, -6 * 60 * 60)

      assert :ok = StaleBuildReaper.perform(%Oban.Job{})

      reloaded = Ash.get!(BuildQueue, row.id, authorize?: false)
      assert reloaded.status == :failed
      assert reloaded.error_message =~ "reaped: age bound"
    end

    # B-781: the orphan fast-path could not see a same-artifact VM recreate.
    #
    # `claimed_by` is `build_agent_<12hex>@<ip>`. When the builder VM is
    # recreated at the SAME artifact and the pool returns the SAME IP, the new
    # node name is byte-identical to the dead claimer's, so the hash comparison
    # sees it as alive and the row waits out the full 90-minute bound.
    #
    # Production, 2026-07-29: a build claimed at 07:12:28 was killed when fusebox
    # recreated the builder at ~07:19. At 08:15 the row was still :building —
    # 63 minutes, builder idle at load 0.00 — blocking that project's queue.
    test "reaps on the fast path when the builder RESTARTED after claiming, same artifact" do
      project = Factory.create!(:project, %{slug: "reaper-#{System.unique_integer([:positive])}"})
      hash = "9f8229060e87"

      row =
        enqueue_and_claim!(
          project.id,
          "deadbeef" <> Integer.to_string(System.unique_integer([:positive])),
          "build_agent_#{hash}@172.20.4.34"
        )

      # Past the 10-min grace but well inside the 90-min age bound: without the
      # restart evidence this row must NOT be reaped.
      backdate_claimed_at!(row.id, -20 * 60)

      # A live replica on the SAME artifact — this is what made the claimer look
      # alive and defeated the original check.
      Repo.query!(
        "INSERT INTO replica_states (id, project_id, server_id, placement_name, observed_version, health, last_heartbeat_at, inserted_at, updated_at) " <>
          "VALUES (gen_random_uuid(), $1, $2, 'default', $3, 'ok', now() at time zone 'utc', now() at time zone 'utc', now() at time zone 'utc')",
        [
          Ecto.UUID.dump!(project.id),
          Ecto.UUID.dump!(Factory.create!(:server, %{name: "s-#{System.unique_integer([:positive])}"}).id),
          hash <> String.duplicate("0", 52)
        ]
      )

      # Control: with no restart evidence the row survives — the claimer looks alive.
      assert :ok = StaleBuildReaper.perform(%Oban.Job{})
      assert Ash.get!(BuildQueue, row.id, authorize?: false).status == :building

      # Now record a VM start for that artifact AFTER the claim: proof the
      # builder was recreated underneath the build.
      Repo.query!(
        "INSERT INTO vm_start_steps (id, project_slug, vm_name, step, duration_ms, outcome, occurred_at, inserted_at, updated_at) " <>
          "VALUES (gen_random_uuid(), 'build_agent', $1, 'total', 1000, 'ok', now() at time zone 'utc', now() at time zone 'utc', now() at time zone 'utc')",
        ["build-agent-" <> hash]
      )

      assert :ok = StaleBuildReaper.perform(%Oban.Job{})
      reloaded = Ash.get!(BuildQueue, row.id, authorize?: false)

      assert reloaded.status == :failed,
             "a builder that restarted after claiming must be reaped on the 10-min path, not the 90-min one"

      assert reloaded.error_message =~ "RESTARTED after claiming"
    end

    # B-716: pin the actual threshold. This value has moved three times
    # (900 → 1800 → 3600 → 2700) and each move was made against a build-time
    # measurement, so a silent drift matters: too low reaps healthy builds (every
    # historical "reaped: stale" row has an age of 1805-1859s — none were zombies),
    # too high leaves a real zombie blocking that project's FIFO claim path for
    # the whole window (manifest §2.3, one :building row per project).
    #
    # Current basis: warm builds are minutes (example_app 182s, ops_center 139s);
    # the binding constraint is a COLD build of a heavy dep tree, which reaped
    # other_app at 2713s while it was still legitimately compiling.
    # If you change @stale_after_seconds, change these numbers and say what you
    # measured — and check it against more than one project.
    test "the threshold is 5400s: just-under survives, just-over is reaped" do
      project =
        Factory.create!(:project, %{slug: "reaper-edge-#{System.unique_integer([:positive])}"})

      under =
        enqueue_and_claim!(project.id, "under#{System.unique_integer([:positive])}")

      backdate_claimed_at!(under.id, -5_340)
      assert :ok = StaleBuildReaper.perform(%Oban.Job{})

      assert Ash.get!(BuildQueue, under.id, authorize?: false).status == :building,
             "a build 89 min in must survive — a cold other_app build was reaped at 45 min while still compiling"

      over =
        enqueue_and_claim!(project.id, "over#{System.unique_integer([:positive])}")

      backdate_claimed_at!(over.id, -5_460)
      assert :ok = StaleBuildReaper.perform(%Oban.Job{})

      assert Ash.get!(BuildQueue, over.id, authorize?: false).status == :failed,
             "a build 91 min in is past every measured build time — reap it"
    end

    test "leaves fresh :building rows alone" do
      project =
        Factory.create!(:project, %{slug: "reaper-fresh-#{System.unique_integer([:positive])}"})

      row =
        enqueue_and_claim!(
          project.id,
          "feedface" <> Integer.to_string(System.unique_integer([:positive]))
        )

      # leave claimed_at at "just now"

      assert :ok = StaleBuildReaper.perform(%Oban.Job{})

      reloaded = Ash.get!(BuildQueue, row.id, authorize?: false)
      assert reloaded.status == :building
      assert reloaded.error_message == nil
    end

    test "ignores rows already past :building" do
      project =
        Factory.create!(:project, %{slug: "reaper-done-#{System.unique_integer([:positive])}"})

      row =
        enqueue_and_claim!(
          project.id,
          "00ddc0de" <> Integer.to_string(System.unique_integer([:positive]))
        )

      row
      |> Ash.Changeset.for_update(:mark_done, %{artifact_hash: String.duplicate("a", 64)}, authorize?: false)
      |> Ash.update!()

      backdate_claimed_at!(row.id, -61 * 60)

      assert :ok = StaleBuildReaper.perform(%Oban.Job{})

      reloaded = Ash.get!(BuildQueue, row.id, authorize?: false)
      assert reloaded.status == :done
    end
  end

  # B-731: claim a row as a specific builder node so the orphan path can be
  # exercised. `claimed_by` is the builder's node name, `<slug>_<12hex>@<ip>`.
  describe "B-731 orphan path — liveness, not age" do
    test "a row claimed by a builder that no longer exists is reaped well before the age bound" do
      project =
        Factory.create!(:project, %{slug: "reaper-orph-#{System.unique_integer([:positive])}"})

      # Some other builder is alive, so the orphan path is armed...
      live_replica!(String.duplicate("a", 64))

      # ...but this row was claimed by a builder that is gone.
      row =
        enqueue_and_claim_as!(
          project.id,
          "gone#{System.unique_integer([:positive])}",
          "build_agent_dead00dead00@172.20.4.99"
        )

      # 20 min: past the 10-min orphan grace, FAR short of the 90-min age bound.
      backdate_claimed_at!(row.id, -20 * 60)

      assert :ok = StaleBuildReaper.perform(%Oban.Job{})

      assert status!(row.id) == :failed,
             "a build whose claiming VM is gone is dead now — it must not wait out the age bound"
    end

    test "a row claimed by a builder that IS alive survives past the orphan grace" do
      project =
        Factory.create!(:project, %{slug: "reaper-alive-#{System.unique_integer([:positive])}"})

      hash = String.duplicate("b", 64)
      live_replica!(hash)

      row =
        enqueue_and_claim_as!(
          project.id,
          "alive#{System.unique_integer([:positive])}",
          "build_agent_#{binary_part(hash, 0, 12)}@172.20.4.34"
        )

      # 45 min — the exact case that killed a healthy other_app build.
      backdate_claimed_at!(row.id, -45 * 60)

      assert :ok = StaleBuildReaper.perform(%Oban.Job{})

      assert status!(row.id) == :building,
             "a slow but LIVE build must be left alone — this is the other_app regression"
    end

    test "fails safe: with no live replicas at all, the orphan path is disabled" do
      project =
        Factory.create!(:project, %{slug: "reaper-blind-#{System.unique_integer([:positive])}"})

      # No live_replica! — an empty set reads as a monitoring outage, not as
      # "every builder is dead". Reaping the whole queue on blindness would be
      # catastrophic, so the orphan path must switch itself off.
      row =
        enqueue_and_claim_as!(
          project.id,
          "blind#{System.unique_integer([:positive])}",
          "build_agent_ffffffffffff@172.20.4.99"
        )

      backdate_claimed_at!(row.id, -20 * 60)

      assert :ok = StaleBuildReaper.perform(%Oban.Job{})

      assert status!(row.id) == :building,
             "no liveness information must mean no orphan reaping"
    end

    test "fails safe: an unparseable claimed_by falls through to the age bound" do
      project =
        Factory.create!(:project, %{slug: "reaper-odd-#{System.unique_integer([:positive])}"})

      live_replica!(String.duplicate("c", 64))

      row =
        enqueue_and_claim_as!(
          project.id,
          "odd#{System.unique_integer([:positive])}",
          "observe-only"
        )

      backdate_claimed_at!(row.id, -20 * 60)

      assert :ok = StaleBuildReaper.perform(%Oban.Job{})

      assert status!(row.id) == :building,
             "claimed_by we cannot parse carries no liveness signal — do not act on it"
    end
  end

  defp enqueue_and_claim_as!(project_id, source_ref, worker_node) do
    BuildQueue
    |> Ash.Changeset.for_create(
      :enqueue,
      %{project_id: project_id, source_ref: source_ref, source_branch: "main"},
      authorize?: false
    )
    |> Ash.create!()
    |> Ash.Changeset.for_update(:claim, %{worker_node: worker_node}, authorize?: false)
    |> Ash.update!()
  end

  # A replica reporting a fresh heartbeat at `hash` — i.e. that builder is alive.
  defp live_replica!(hash) do
    project =
      Factory.create!(:project, %{slug: "reaper-live-#{System.unique_integer([:positive])}"})

    server =
      Factory.create!(:server, %{name: "reaper-live-srv-#{System.unique_integer([:positive])}"})

    OpsCenter.Domain.ReplicaState
    |> Ash.Changeset.for_create(
      :record_heartbeat,
      %{
        project_id: project.id,
        server_id: server.id,
        vm_name: "vm-#{binary_part(hash, 0, 12)}",
        observed_version: hash,
        last_heartbeat_at: DateTime.utc_now(),
        health: :ok
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp status!(id), do: Ash.get!(BuildQueue, id, authorize?: false).status

  defp enqueue_and_claim!(project_id, source_ref, worker \\ "test-worker") do
    BuildQueue
    |> Ash.Changeset.for_create(
      :enqueue,
      %{project_id: project_id, source_ref: source_ref, source_branch: "main"},
      authorize?: false
    )
    |> Ash.create!()
    |> Ash.Changeset.for_update(:claim, %{worker_node: worker}, authorize?: false)
    |> Ash.update!()
  end

  defp backdate_claimed_at!(id, offset_seconds) do
    new_ts = DateTime.shift(DateTime.utc_now(), second: offset_seconds)

    {1, _} =
      Repo.update_all(
        from(bq in "build_queue", where: bq.id == ^Ecto.UUID.dump!(id)),
        set: [claimed_at: new_ts]
      )

    :ok
  end
end

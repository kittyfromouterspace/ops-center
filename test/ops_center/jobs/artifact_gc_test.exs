defmodule OpsCenter.Jobs.ArtifactGcTest do
  use OpsCenter.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Jobs.ArtifactGc
  alias OpsCenter.Repo

  describe "perform/1 — phase 1 mark_eligible" do
    test "marks old :ready artifacts not pinned by any ProjectIntent as :gc_eligible" do
      project = Factory.create!(:project, %{slug: "gc-#{System.unique_integer([:positive])}"})

      artifact = create_artifact!(project.id, status: :ready, hash: random_hash())
      backdate_inserted_at!(artifact.id, -8 * 24 * 3600)

      assert :ok = ArtifactGc.perform(%Oban.Job{})

      reloaded = Ash.get!(BuildArtifact, artifact.id, authorize?: false)
      assert reloaded.status == :gc_eligible
    end

    test "leaves :ready artifacts pinned by a ProjectIntent.desired_version alone" do
      project =
        Factory.create!(:project, %{slug: "gc-pinned-#{System.unique_integer([:positive])}"})

      hash = random_hash()
      artifact = create_artifact!(project.id, status: :ready, hash: hash)
      backdate_inserted_at!(artifact.id, -8 * 24 * 3600)

      ProjectIntent
      |> Ash.Changeset.for_create(
        :create,
        %{project_id: project.id, desired_version: hash, replica_servers: ["server1"]},
        authorize?: false
      )
      |> Ash.create!()

      assert :ok = ArtifactGc.perform(%Oban.Job{})

      reloaded = Ash.get!(BuildArtifact, artifact.id, authorize?: false)
      assert reloaded.status == :ready
    end

    test "leaves recent :ready artifacts alone (within keep window)" do
      project =
        Factory.create!(:project, %{slug: "gc-recent-#{System.unique_integer([:positive])}"})

      artifact = create_artifact!(project.id, status: :ready, hash: random_hash())

      # leave inserted_at at "just now"

      assert :ok = ArtifactGc.perform(%Oban.Job{})

      reloaded = Ash.get!(BuildArtifact, artifact.id, authorize?: false)
      assert reloaded.status == :ready
    end
  end

  describe "perform/1 — phase 2 delete" do
    test "mark_status to :gc_eligible stamps gc_eligible_at exactly once" do
      project =
        Factory.create!(:project, %{slug: "gc-stamp-#{System.unique_integer([:positive])}"})

      artifact = create_artifact!(project.id, status: :ready, hash: random_hash())
      assert is_nil(artifact.gc_eligible_at)

      marked =
        artifact
        |> Ash.Changeset.for_update(:mark_status, %{new_status: :gc_eligible}, authorize?: false)
        |> Ash.update!(authorize?: false)

      assert %DateTime{} = marked.gc_eligible_at
    end

    test "leaves freshly-eligible artifacts during the grace window" do
      project =
        Factory.create!(:project, %{slug: "gc-grace-#{System.unique_integer([:positive])}"})

      Factory.create!(:server, %{name: "gc-grace-srv-#{System.unique_integer([:positive])}"})

      # Mark via :mark_status so gc_eligible_at is stamped "just now" —
      # under the 1d grace window.
      artifact =
        project.id
        |> create_artifact!(status: :ready, hash: random_hash())
        |> Ash.Changeset.for_update(:mark_status, %{new_status: :gc_eligible}, authorize?: false)
        |> Ash.update!(authorize?: false)

      log = capture_log(fn -> assert :ok = ArtifactGc.perform(%Oban.Job{}) end)

      # Gate blocked: no delete attempt at all (a gate-passed row would
      # log "deferring row <hash>" here since the test rm always fails).
      refute log =~ String.slice(artifact.artifact_hash, 0, 12)
      assert {:ok, _} = Ash.get(BuildArtifact, artifact.id, authorize?: false)
    end

    test "2026-06-07 regression: a churned updated_at must NOT reset the grace clock" do
      project =
        Factory.create!(:project, %{slug: "gc-churn-#{System.unique_integer([:positive])}"})

      # A known server whose rm will fail (no fusebox node in test) — so a
      # row that PASSES the grace gate is observable via the "deferring
      # row" log line, the only side effect reachable without a live node.
      Factory.create!(:server, %{name: "gc-churn-srv-#{System.unique_integer([:positive])}"})

      artifact =
        project.id
        |> create_artifact!(status: :ready, hash: random_hash())
        |> Ash.Changeset.for_update(:mark_status, %{new_status: :gc_eligible}, authorize?: false)
        |> Ash.update!(authorize?: false)

      # The incident shape: gc_eligible for days, but updated_at perpetually
      # fresh (the Fusebox inventory reconciliation rewrote every row every
      # cycle). With the old updated_at gate this row lived forever — GC
      # never deleted a single file and the stores hit 381/615 GB.
      backdate_gc_eligible_at!(artifact.id, -2 * 24 * 3600)
      # updated_at stays "just now" (churned). The gate must still pass.

      log = capture_log(fn -> assert :ok = ArtifactGc.perform(%Oban.Job{}) end)

      assert log =~
               "ArtifactGc deferring row artifact_hash=#{String.slice(artifact.artifact_hash, 0, 12)}"
    end

    test "legacy rows (NULL gc_eligible_at, marked before the column existed) are past-grace" do
      project =
        Factory.create!(:project, %{slug: "gc-legacy-#{System.unique_integer([:positive])}"})

      Factory.create!(:server, %{name: "gc-legacy-srv-#{System.unique_integer([:positive])}"})

      # Created directly at :gc_eligible — bypasses :mark_status, so
      # gc_eligible_at is NULL (the pre-fix production rows).
      artifact =
        create_artifact!(project.id,
          status: :gc_eligible,
          hash: random_hash(),
          present_on_servers: []
        )

      log = capture_log(fn -> assert :ok = ArtifactGc.perform(%Oban.Job{}) end)

      assert log =~
               "ArtifactGc deferring row artifact_hash=#{String.slice(artifact.artifact_hash, 0, 12)}"
    end

    test "leaves :gc_eligible artifacts whose peer rm fails" do
      project =
        Factory.create!(:project, %{slug: "gc-unreachable-#{System.unique_integer([:positive])}"})

      # A known server with no fusebox node configured → resolve_node
      # returns :unknown_server, rm_one_server reports a failure, and the
      # row is deferred. Post-2026-06-07 the rm targets the Server
      # resource, not present_on_servers (B-106 name mixing).
      #
      # It must be in the fusebox host config or B-866's structural filter
      # drops it first and this deferral would come from the wrong branch —
      # a genuine RM FAILURE is the thing under test, not "no hosts".
      Factory.create!(:server, %{name: "bogus-server-no-config"})
      with_fusebox_hosts(["bogus-server-no-config"])

      artifact =
        create_artifact!(project.id,
          status: :gc_eligible,
          hash: random_hash(),
          present_on_servers: []
        )

      assert :ok = ArtifactGc.perform(%Oban.Job{})

      assert {:ok, reloaded} = Ash.get(BuildArtifact, artifact.id, authorize?: false)
      assert reloaded.status == :gc_eligible
    end

    test "defers when no Server rows are readable (refuses a vacuous delete)" do
      project =
        Factory.create!(:project, %{slug: "gc-noserver-#{System.unique_integer([:positive])}"})

      artifact =
        create_artifact!(project.id,
          status: :gc_eligible,
          hash: random_hash(),
          present_on_servers: []
        )

      # No Factory.create!(:server, ...) in this test — known_servers()
      # is empty, so "all zero servers succeeded" must NOT destroy the row.
      assert :ok = ArtifactGc.perform(%Oban.Job{})

      assert {:ok, reloaded} = Ash.get(BuildArtifact, artifact.id, authorize?: false)
      assert reloaded.status == :gc_eligible
    end

    test "B-866: a non-fusebox host in the servers table cannot stall GC" do
      # server3 is :online, holds a PG replica + a raft vote + every offsite
      # backup, and deliberately runs NO fusebox. B-822 correctly added it to
      # the servers table; every delete then deferred forever on
      # {"server3", {:error, :node_unreachable}} — 12 artifacts, 2.7 days.
      project =
        Factory.create!(:project, %{slug: "gc-b862-#{System.unique_integer([:positive])}"})

      Factory.create!(:server, %{name: "server4"})
      Factory.create!(:server, %{name: "server3-like-voter"})
      # Only server4 runs fusebox.
      with_fusebox_hosts(["server4"])

      artifact =
        create_artifact!(project.id,
          status: :gc_eligible,
          hash: random_hash(),
          present_on_servers: []
        )

      assert :ok = ArtifactGc.perform(%Oban.Job{})

      # server4 has no resolvable node in test either, so the row still defers —
      # but it must defer on server4's failure ALONE. The voter must never
      # appear, because it can never succeed and would pin the row forever.
      assert {:ok, reloaded} = Ash.get(BuildArtifact, artifact.id, authorize?: false)
      assert reloaded.status == :gc_eligible
      refute "server3-like-voter" in ArtifactGc.artifact_hosts(["server4", "server3-like-voter"])
    end
  end

  describe "artifact_hosts/1 (pure) — B-866 structural filter" do
    test "keeps only hosts the fusebox config knows how to reach" do
      with_fusebox_hosts(["server4", "server5"])

      assert ArtifactGc.artifact_hosts(["server4", "server3", "server5"]) == [
               "server4",
               "server5"
             ]
    end

    test "a db_voter is dropped even though it is perfectly online" do
      # The status filter cannot express "structurally has no fusebox" — that
      # gap is the whole bug.
      with_fusebox_hosts(["server4", "server5", "server6", "server7"])

      assert ArtifactGc.artifact_hosts(["server3"]) == []
    end

    test "a fusebox host with no Server row is still targeted (files must not outlive rows)" do
      # This direction must stay fail-safe: the caller passes online DB names,
      # so absence here means the host simply had no row — over-deleting is a
      # no-op (:enoent counts as success) but under-deleting orphans a file.
      with_fusebox_hosts(["server4", "server5"])

      assert ArtifactGc.artifact_hosts(["server4"]) == ["server4"]
    end

    test "an empty fusebox config yields no targets, hitting the vacuous-delete guard" do
      with_fusebox_hosts([])

      assert ArtifactGc.artifact_hosts(["server4", "server5"]) == []
    end
  end

  # Pin FirecrackerManager's :hosts for one test, restoring the prior value.
  defp with_fusebox_hosts(names) do
    key = OpsCenter.Infrastructure.FirecrackerManager
    prior = Application.get_env(:ops_center, key, [])

    Application.put_env(
      :ops_center,
      key,
      Keyword.put(prior, :hosts, Map.new(names, &{&1, "127.0.0.1"}))
    )

    on_exit(fn -> Application.put_env(:ops_center, key, prior) end)
  end

  defp create_artifact!(project_id, opts) do
    BuildArtifact
    |> Ash.Changeset.for_create(
      :create,
      %{
        project_id: project_id,
        artifact_hash: Keyword.fetch!(opts, :hash),
        source_ref: "deadbeef",
        status: Keyword.fetch!(opts, :status),
        present_on_servers: Keyword.get(opts, :present_on_servers, [])
      },
      authorize?: false
    )
    |> Ash.create!()
  end

  defp random_hash do
    1..64
    |> Enum.map(fn _ ->
      Enum.random([?0, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?a, ?b, ?c, ?d, ?e, ?f])
    end)
    |> List.to_string()
  end

  defp backdate_inserted_at!(id, offset_seconds) do
    new_ts = DateTime.shift(DateTime.utc_now(), second: offset_seconds)

    {1, _} =
      Repo.update_all(
        from(ba in "build_artifacts", where: ba.id == ^Ecto.UUID.dump!(id)),
        set: [inserted_at: new_ts]
      )

    :ok
  end

  defp backdate_gc_eligible_at!(id, offset_seconds) do
    new_ts = DateTime.shift(DateTime.utc_now(), second: offset_seconds)

    {1, _} =
      Repo.update_all(
        from(ba in "build_artifacts", where: ba.id == ^Ecto.UUID.dump!(id)),
        set: [gc_eligible_at: new_ts]
      )

    :ok
  end
end

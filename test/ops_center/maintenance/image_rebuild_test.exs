defmodule OpsCenter.Maintenance.ImageRebuildTest do
  @moduledoc """
  B-1599 — a same-commit guest image rebuild: queued through the normal build
  path for the DEPLOYED commit only, refused for pinned intents, bare metal,
  and an in-flight push or build.
  """

  use OpsCenter.DataCase, async: true

  alias OpsCenter.Domain.Alert
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Maintenance.ImageRebuild
  alias OpsCenter.Repo

  @hash String.duplicate("c", 64)

  defp project(attrs \\ %{}) do
    Factory.create!(
      :project,
      Map.merge(%{slug: "rb-#{System.unique_integer([:positive])}"}, attrs)
    )
  end

  # A project running artifact @hash built from `sha`, intent converged on it.
  defp deployed(project, sha) do
    ProjectIntent
    |> Ash.Changeset.for_create(
      :upsert_for_project,
      %{project_id: project.id, desired_source_ref: sha, source_branch: "main"},
      authorize?: false
    )
    |> Ash.create!()

    {:ok, pid_bin} = Ecto.UUID.dump(project.id)

    # :ready via raw SQL fires the promote trigger — desired_version := @hash.
    Repo.query!(
      """
      INSERT INTO build_artifacts
        (id, project_id, artifact_hash, source_ref, status, build_finished_at, inserted_at, updated_at)
      VALUES (gen_random_uuid(), $1, $2, $3, 'ready', NOW() - INTERVAL '14 days', NOW(), NOW())
      """,
      [pid_bin, @hash, sha]
    )

    stale_alert(project)
    project
  end

  # The alert the rebuild answers: GuestImageStale's `<server>/<slug>` scope.
  defp stale_alert(project, status \\ :active) do
    Alert.upsert_for_service!(
      %{
        service_name: "server4/#{project.slug}",
        alert_type: :guest_image_stale,
        severity: :warning,
        status: status,
        message: "guest image 14 days old",
        metadata: %{}
      },
      authorize?: false
    )
  end

  defp capture_enqueue do
    test_pid = self()

    fn project, sha, branch ->
      send(test_pid, {:enqueue, project.slug, sha, branch})
      :ok
    end
  end

  test "queues a build of the deployed commit through the build path" do
    p = deployed(project(), "sha-live")

    assert {:ok, outcome} = ImageRebuild.rebuild(p.slug, enqueue: capture_enqueue())
    assert outcome =~ "rebuild of #{p.slug} @ sha-live queued"
    assert outcome =~ "cccccccccccc"
    assert_received {:enqueue, slug, "sha-live", "main"}
    assert slug == p.slug
  end

  test "the real enqueue lands a BuildQueue row for that commit" do
    require Ash.Query

    p = deployed(project(), "sha-real")

    assert {:ok, _} = ImageRebuild.rebuild(p.slug)

    assert [%{source_ref: "sha-real", status: :queued}] =
             BuildQueue
             |> Ash.Query.filter(project_id == ^p.id)
             |> Ash.read!(authorize?: false)

    # ...and a second request while it is queued is refused, not stacked.
    assert {:error, :build_in_flight} = ImageRebuild.rebuild(p.slug)
  end

  test "a pinned intent is the operator's cadence — refused" do
    require Ash.Query

    p = deployed(project(), "sha-pin")

    ProjectIntent
    |> Ash.Query.filter(project_id == ^p.id)
    |> Ash.read_one!(authorize?: false)
    |> Ash.Changeset.for_update(:update, %{version_pinned: true}, authorize?: false)
    |> Ash.update!()

    assert {:error, :version_pinned} = ImageRebuild.rebuild(p.slug, enqueue: capture_enqueue())
    refute_received {:enqueue, _, _, _}
  end

  test "a push in flight (intent targets a newer commit) is refused" do
    require Ash.Query

    p = deployed(project(), "sha-old")

    ProjectIntent
    |> Ash.Query.filter(project_id == ^p.id)
    |> Ash.read_one!(authorize?: false)
    |> Ash.Changeset.for_update(:update, %{desired_source_ref: "sha-new"}, authorize?: false)
    |> Ash.update!()

    assert {:error, {:deploy_in_flight, "sha-new"}} =
             ImageRebuild.rebuild(p.slug, enqueue: capture_enqueue())
  end

  test "bare metal, unknown, and never-built projects are refused" do
    assert {:error, :bare_metal_has_no_guest_image} =
             ImageRebuild.rebuild(project(%{deploy_strategy: :bare_metal}).slug)

    assert {:error, {:unknown_project, "nope"}} = ImageRebuild.rebuild("nope")
    assert {:error, :no_intent} = ImageRebuild.rebuild(project().slug)
  end

  describe "only for a stale image (2026-10-21)" do
    test "refused when the project has no open guest_image_stale alert" do
      p = deployed(project(), "sha-live")

      assert {:error, :no_guest_image_stale_alert} =
               ImageRebuild.rebuild(p.slug,
                 enqueue: capture_enqueue(),
                 image_stale?: fn _ -> false end
               )

      refute_received {:enqueue, _, _, _}
    end

    test "an acknowledged stale-image alert still counts" do
      assert stale_alert(project(), :acknowledged).service_name
             |> slug_of()
             |> ImageRebuild.image_stale?()
    end

    test "the alert must be this project's, on any server or placement" do
      assert ImageRebuild.alert_for?("server4/blog", "blog")
      assert ImageRebuild.alert_for?("server5/example_app/ingest", "example_app")
      refute ImageRebuild.alert_for?("server4/blog_admin", "blog")
      refute ImageRebuild.alert_for?("server4/example_app", "blog")
      refute ImageRebuild.alert_for?(nil, "blog")
    end
  end

  defp slug_of(service_name), do: service_name |> String.split("/") |> Enum.at(1)
end

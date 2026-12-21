defmodule OpsCenter.Deploys.RollbackWatchTest do
  @moduledoc """
  B-2771: a deploy that regresses within the soak window repins to the
  previous ready artifact and files a finding. The owner's bound — any
  health transition or error-rate spike on the deployed project.
  """

  use OpsCenter.DataCase, async: false

  alias OpsCenter.Deploys.RollbackWatch
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.Deployment
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReleaseCandidate
  alias OpsCenter.Factory
  alias OpsCenter.Insight.Signal
  alias OpsCenter.Planning.BacklogItem

  require Ash.Query

  setup do
    project = Factory.create!(:project, %{slug: "rbwatch", database_name: "rbwatch_db"})

    old = ready_artifact(project, "aaaaaaaaaaa1", 20)
    new = ready_artifact(project, "bbbbbbbbbbb2", 10)

    deploy =
      Deployment.create!(
        %{
          project_id: project.id,
          version: new.artifact_hash,
          status: :completed,
          strategy: :rolling,
          started_at: DateTime.shift(DateTime.utc_now(), minute: -30),
          completed_at: DateTime.shift(DateTime.utc_now(), minute: -20)
        },
        authorize?: false
      )

    {:ok, intent} = set_intent(project, new.artifact_hash)

    %{
      project: project,
      old: old,
      new: new,
      deploy: deploy,
      intent: intent
    }
  end

  defp ready_artifact(project, hash, minutes_ago) do
    BuildArtifact.create!(
      %{
        project_id: project.id,
        artifact_hash: hash,
        source_ref: "src-#{hash}",
        status: :ready,
        build_started_at: DateTime.shift(DateTime.utc_now(), minute: -(minutes_ago + 5)),
        build_finished_at: DateTime.shift(DateTime.utc_now(), minute: -minutes_ago)
      },
      authorize?: false
    )
  end

  defp set_intent(project, version) do
    case ProjectIntent
         |> Ash.Query.filter(project_id == ^project.id)
         |> Ash.read(authorize?: false) do
      {:ok, [intent | _]} ->
        intent
        |> Ash.update!(
          %{desired_version: version, desired_version_set_at: DateTime.utc_now()},
          authorize?: false
        )
        |> then(&{:ok, &1})

      _ ->
        %{
          project_id: project.id,
          desired_version: version,
          source_ref: "src-#{version}"
        }
        |> ProjectIntent.create!(authorize?: false)
        |> then(&{:ok, &1})
    end
  end

  defp health_transition(project, at) do
    Signal.create!(
      %{
        kind: :health_transition,
        source_ref: "health:#{project.slug}:#{:erlang.unique_integer()}",
        entities: ["project:#{project.slug}", "server:server5"],
        facts: %{"from" => "healthy", "to" => "stale"},
        observed_at: at
      },
      authorize?: false
    )
  end

  test "a health transition after the deploy repins to the previous artifact", %{
    project: project,
    old: old,
    deploy: deploy
  } do
    # After the deploy completed: the regression.
    health_transition(project, DateTime.shift(deploy.completed_at, minute: 5))

    assert [%{project: slug, rolled_back_to: back}] = RollbackWatch.run()
    assert slug == project.slug
    assert back == old.artifact_hash

    # The intent now points at the previous artifact.
    intent =
      ProjectIntent
      |> Ash.Query.filter(project_id == ^project.id)
      |> Ash.read_one!(authorize?: false)

    assert intent.desired_version == old.artifact_hash

    # The finding names both versions.
    source = "ops-agent:rollback_watch:deploy-rollback/#{project.slug}/#{deploy.version}"

    assert {:ok, [finding]} =
             BacklogItem
             |> Ash.Query.filter(source == ^source)
             |> Ash.read(authorize?: false)

    assert finding.title =~ "rolled back automatically"
  end

  test "B-4874: rolling back a platform release pauses the release channel", %{
    project: project,
    new: new,
    deploy: deploy
  } do
    %{version: "v1.2.0", tags: %{}}
    |> ReleaseCandidate.discover!(authorize?: false)
    |> ReleaseCandidate.record!(
      %{state: :rolling_out, artifacts: %{project.slug => new.artifact_hash}},
      authorize?: false
    )

    health_transition(project, DateTime.shift(deploy.completed_at, minute: 5))
    assert [_] = RollbackWatch.run()

    channel = OpsCenter.Domain.ReleaseChannel.get()
    assert channel.paused_reason =~ "v1.2.0 rolled back on #{project.slug}"
  end

  test "B-4874: never rolls back onto a release artifact that was not rolled out", %{
    project: project,
    old: old,
    deploy: deploy
  } do
    # built and verified for a release still waiting for approval: newer than old
    BuildArtifact.create!(
      %{
        project_id: project.id,
        artifact_hash: "unapproved01",
        source_ref: "src-unapproved",
        status: :ready,
        release_tag: "v9.9.9",
        release_tag_signer: "SHA256:x",
        build_finished_at: DateTime.shift(DateTime.utc_now(), minute: -1)
      },
      authorize?: false
    )

    %{version: "v9.9.9", tags: %{}}
    |> ReleaseCandidate.discover!(authorize?: false)
    |> ReleaseCandidate.record!(%{state: :awaiting_approval}, authorize?: false)

    health_transition(project, DateTime.shift(deploy.completed_at, minute: 5))
    assert [%{rolled_back_to: back}] = RollbackWatch.run()
    assert back == old.artifact_hash
  end

  test "a regression BEFORE the deploy window is not the deploy's fault — no rollback", %{
    project: project,
    old: _old,
    deploy: deploy
  } do
    health_transition(project, DateTime.shift(deploy.completed_at, minute: -5))

    assert [] = RollbackWatch.run()
  end

  test "a second pass does not roll back again — the intent no longer matches", %{
    project: project,
    old: old,
    deploy: deploy
  } do
    health_transition(project, DateTime.shift(deploy.completed_at, minute: 5))

    assert [_] = RollbackWatch.run()
    assert [] = RollbackWatch.run()

    intent =
      ProjectIntent
      |> Ash.Query.filter(project_id == ^project.id)
      |> Ash.read_one!(authorize?: false)

    assert intent.desired_version == old.artifact_hash
  end

  test "no deployments in the soak window → nothing happens", %{project: project} do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read_one!(authorize?: false)
    |> Ash.destroy!(authorize?: false)

    Deployment
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&(&1.project_id == project.id))
    |> Enum.each(&Ash.destroy!(&1, authorize?: false))

    assert [] = RollbackWatch.run()
  end
end

defmodule OpsCenter.ReleaseChannel.RolloutTest do
  @moduledoc """
  B-4874: from a signed tag found on the platform repos to a converged
  rollout, one tick at a time. Tags come from a stub source; builds, artifacts
  and replica heartbeats are written the way the builder and the agents write
  them.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.ReleaseCandidate
  alias OpsCenter.Domain.ReleaseChannel
  alias OpsCenter.Domain.ReplicaState
  alias OpsCenter.Factory
  alias OpsCenter.ReleaseChannel.Poller
  alias OpsCenter.ReleaseChannel.Rollout

  require Ash.Query

  @signers ~s(releases@example namespaces="git" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFYnyNXuN2yKMbjZU3bPtMvCR6rb3o8ByOoB/3DHp/Ka)
  @fp "SHA256:FmUjiHjrh6w1/mD6MDekBypACHFXeWn/pgUu4eTFI1k"
  @slugs ["fusebox", "build_agent", "ops_center"]
  # a Monday, 03:00 UTC
  @now ~U[2026-12-21 03:00:00.000000Z]

  defmodule StubTags do
    @moduledoc false
    def list(owner_repo), do: {:ok, Map.get(tags(), owner_repo, %{})}

    def peel(owner_repo, tag) do
      case get_in(tags(), [owner_repo, tag]) do
        nil -> {:error, :not_found}
        commit -> {:ok, %{commit: commit, message: Map.get(messages(), tag, "release #{tag}")}}
      end
    end

    defp tags, do: Application.get_env(:ops_center, :release_stub_tags, %{})
    defp messages, do: Application.get_env(:ops_center, :release_stub_messages, %{})
  end

  setup do
    Application.put_env(:ops_center, :release_tag_source, StubTags)

    on_exit(fn ->
      Application.delete_env(:ops_center, :release_tag_source)
      Application.delete_env(:ops_center, :release_stub_tags)
      Application.delete_env(:ops_center, :release_stub_messages)
    end)

    server = Factory.create!(:server, %{name: "s1"})

    projects =
      Map.new(@slugs, fn slug ->
        project =
          Factory.create!(:project, %{
            slug: slug,
            repo: "https://github.com/example/#{slug}.git",
            target_servers: ["s1"]
          })

        {:ok, project} =
          project
          |> Ash.Changeset.for_update(:adopt_as_system, %{branch: "v1.1.9"})
          |> Ash.update(authorize?: false)

        intent!(project, "old-#{slug}")
        {slug, project}
      end)

    {:ok, _} =
      ReleaseChannel.set_signers(ReleaseChannel.get(), %{allowed_signers: @signers}, authorize?: false)

    %{server: server, projects: projects}
  end

  defp intent!(project, version) do
    attrs = %{
      desired_version: version,
      replica_servers: ["s1"],
      version_pinned: true,
      paused: false
    }

    case ProjectIntent
         |> Ash.Query.filter(project_id == ^project.id)
         |> Ash.read!(authorize?: false) do
      [intent | _] ->
        intent |> Ash.Changeset.for_update(:update, attrs) |> Ash.update!(authorize?: false)

      [] ->
        ProjectIntent.create!(Map.put(attrs, :project_id, project.id), authorize?: false)
    end
  end

  defp desired(project) do
    {:ok, [intent | _]} =
      ProjectIntent |> Ash.Query.filter(project_id == ^project.id) |> Ash.read(authorize?: false)

    intent.desired_version
  end

  defp configure!(attrs) do
    {:ok, channel} = ReleaseChannel.configure(ReleaseChannel.get(), attrs, authorize?: false)

    channel
  end

  defp commit(slug), do: String.pad_trailing(slug, 40, "0")

  defp publish!(tag, opts \\ []) do
    repos = Keyword.get(opts, :repos, @slugs)

    Application.put_env(
      :ops_center,
      :release_stub_tags,
      Map.new(repos, &{"example/#{&1}", %{tag => commit(&1)}})
    )

    if msg = opts[:message],
      do: Application.put_env(:ops_center, :release_stub_messages, %{tag => msg})
  end

  defp verified_artifacts!(projects, tag, opts \\ []) do
    for slug <- Keyword.get(opts, :only, @slugs) do
      BuildArtifact.create!(
        %{
          project_id: projects[slug].id,
          artifact_hash: "hash-#{slug}",
          source_ref: commit(slug),
          status: :ready,
          release_tag: tag,
          release_tag_signer: Keyword.get(opts, :signer, @fp)
        },
        authorize?: false
      )
    end
  end

  defp heartbeat!(project, server, version) do
    ReplicaState
    |> Ash.Changeset.for_create(:create, %{
      project_id: project.id,
      server_id: server.id,
      observed_version: version,
      health: :ok,
      last_heartbeat_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false)
  end

  defp candidate do
    {:ok, [c]} = Ash.read(ReleaseCandidate, authorize?: false)
    c
  end

  defp ready_candidate!(ctx, opts \\ []) do
    configure!(Keyword.get(opts, :channel, %{channel: :stable}))
    publish!("v1.2.0", opts)
    :ok = Poller.check(@now)
    Rollout.tick(@now)
    verified_artifacts!(ctx.projects, "v1.2.0")
    Rollout.tick(@now)
    candidate()
  end

  describe "discovery" do
    test "finds the newest signed-tag release on every platform repo" do
      configure!(%{channel: :stable})
      publish!("v1.2.0", message: "OpsCenter 1.2.0\n\nMigrations: breaking\n")

      assert :ok = Poller.check(@now)
      c = candidate()
      assert c.version == "v1.2.0"
      assert c.state == :discovered
      assert c.breaking_migrations
      assert c.tags == Map.new(@slugs, &{&1, commit(&1)})
    end

    test "an off or paused channel finds nothing" do
      publish!("v1.2.0")
      assert :ok = Poller.check(@now)
      assert {:ok, []} = Ash.read(ReleaseCandidate, authorize?: false)

      %{channel: :stable} |> configure!() |> ReleaseChannel.pause!("test", authorize?: false)
      assert :ok = Poller.check(@now)
      assert {:ok, []} = Ash.read(ReleaseCandidate, authorize?: false)
    end

    test "a version missing on one repo is not a release yet" do
      configure!(%{channel: :stable})
      publish!("v1.2.0", repos: ["fusebox", "ops_center"])
      assert :ok = Poller.check(@now)
      assert {:ok, []} = Ash.read(ReleaseCandidate, authorize?: false)
    end
  end

  describe "builds" do
    test "a discovered release enqueues one verified build per project and touches no intent",
         %{projects: projects} do
      configure!(%{channel: :stable})
      publish!("v1.2.0")
      :ok = Poller.check(@now)

      Rollout.tick(@now)

      assert candidate().state == :building

      rows = Ash.read!(BuildQueue, authorize?: false)
      assert length(rows) == 3
      assert Enum.all?(rows, &(&1.verify_tag == "v1.2.0" and &1.source_branch == "v1.2.0"))
      assert Enum.sort(Enum.map(rows, & &1.source_ref)) == Enum.sort(Enum.map(@slugs, &commit/1))

      for slug <- @slugs, do: assert(desired(projects[slug]) == "old-#{slug}")
    end

    test "ready only when every project has a verified artifact of that tag", %{
      projects: projects
    } do
      configure!(%{channel: :stable})
      publish!("v1.2.0")
      :ok = Poller.check(@now)
      Rollout.tick(@now)

      verified_artifacts!(projects, "v1.2.0", only: ["fusebox", "build_agent"])
      Rollout.tick(@now)
      assert candidate().state == :building

      # same commit, built without verification: does not count
      BuildArtifact.create!(
        %{
          project_id: projects["ops_center"].id,
          artifact_hash: "unverified",
          source_ref: commit("ops_center"),
          status: :ready
        },
        authorize?: false
      )

      Rollout.tick(@now)
      assert candidate().state == :building

      verified_artifacts!(projects, "v1.2.0", only: ["ops_center"])
      Rollout.tick(@now)
      c = candidate()
      assert c.state == :ready
      assert c.artifacts["ops_center"] == "hash-ops_center"
    end

    test "a refused tag rejects the release and pauses the channel" do
      configure!(%{channel: :stable})
      publish!("v1.2.0")
      :ok = Poller.check(@now)
      Rollout.tick(@now)

      [row | _] = Ash.read!(BuildQueue, authorize?: false)

      row
      |> Ash.Changeset.for_update(:mark_failed, %{
        error_message: "release tag v1.2.0 refused: bad_signature"
      })
      |> Ash.update!(authorize?: false)

      Rollout.tick(@now)

      assert candidate().state == :rejected
      assert ReleaseChannel.get().paused_at
    end
  end

  describe "apply modes" do
    test "approve: a proposal waits for a person; approval starts the rollout", ctx do
      c = ready_candidate!(ctx)
      assert c.state == :ready
      Rollout.tick(@now)

      c = candidate()
      assert c.state == :awaiting_approval
      {:ok, proposal} = AgentActionProposal.get(c.approval_proposal_id, authorize?: false)
      assert proposal.tool_name == "apply_release"
      assert proposal.status == :awaiting_approval

      Rollout.tick(@now)
      assert candidate().state == :awaiting_approval

      admin = Factory.create!(:admin, %{})
      {:ok, _} = AgentActionProposal.approve(proposal, "go", actor: admin)

      Rollout.tick(@now)
      assert candidate().state == :rolling_out
    end

    test "a rejected approval rejects the release", ctx do
      ready_candidate!(ctx)
      Rollout.tick(@now)

      {:ok, proposal} =
        AgentActionProposal.get(candidate().approval_proposal_id, authorize?: false)

      admin = Factory.create!(:admin, %{})
      {:ok, _} = AgentActionProposal.reject(proposal, "not now", actor: admin)

      Rollout.tick(@now)
      assert candidate().state == :rejected
    end

    test "notify: nothing rolls out and no proposal is raised", ctx do
      ready_candidate!(ctx, channel: %{channel: :stable, mode: :notify})
      Rollout.tick(@now)
      c = candidate()
      assert c.state == :ready
      assert is_nil(c.approval_proposal_id)
    end

    test "auto: starts inside the window, waits outside it", ctx do
      ready_candidate!(ctx,
        channel: %{channel: :stable, mode: :auto, window_start_hour: 4, window_end_hour: 6}
      )

      Rollout.tick(@now)
      assert candidate().state == :ready

      Rollout.tick(~U[2026-12-21 04:30:00.000000Z])
      assert candidate().state == :rolling_out
    end

    test "auto: breaking migrations still need approval", ctx do
      ready_candidate!(ctx,
        channel: %{channel: :stable, mode: :auto},
        message: "x\nMigrations: breaking\n"
      )

      Rollout.tick(@now)
      assert candidate().state == :awaiting_approval
    end
  end

  describe "rollout" do
    setup ctx do
      ready_candidate!(ctx, channel: %{channel: :stable, mode: :auto})
      Rollout.tick(@now)
      assert candidate().state == :rolling_out
      :ok
    end

    test "host agent, then builder, then control plane, each after the last converged", ctx do
      %{projects: p, server: s} = ctx

      Rollout.tick(@now)
      assert desired(p["fusebox"]) == "hash-fusebox"
      assert desired(p["build_agent"]) == "old-build_agent"
      assert Ash.get!(Project, p["fusebox"].id, authorize?: false).branch == "v1.2.0"

      Rollout.tick(@now)
      assert desired(p["build_agent"]) == "old-build_agent"

      heartbeat!(p["fusebox"], s, "hash-fusebox")
      Rollout.tick(@now)
      assert desired(p["build_agent"]) == "hash-build_agent"
      assert desired(p["ops_center"]) == "old-ops_center"

      heartbeat!(p["build_agent"], s, "hash-build_agent")
      Rollout.tick(@now)
      assert desired(p["ops_center"]) == "hash-ops_center"

      heartbeat!(p["ops_center"], s, "hash-ops_center")
      Rollout.tick(@now)
      c = candidate()
      assert c.state == :done
      assert c.finished_at
    end

    test "a step that does not converge in time fails the release and pauses the channel" do
      Rollout.tick(@now)
      Rollout.tick(DateTime.shift(@now, hour: 2))

      c = candidate()
      assert c.state == :failed
      assert c.error =~ "fusebox"
      assert ReleaseChannel.get().paused_at
    end

    test "a rollback of a channel deploy pauses the channel", ctx do
      Rollout.tick(@now)
      :ok = Rollout.rolled_back(ctx.projects["fusebox"], "hash-fusebox")

      assert candidate().state == :rolled_back
      assert ReleaseChannel.get().paused_reason =~ "v1.2.0"
    end

    test "a paused channel stops the rollout before the next step" do
      Rollout.tick(@now)
      ReleaseChannel.pause!(ReleaseChannel.get(), "operator", authorize?: false)
      Rollout.tick(@now)
      assert candidate().state == :failed
    end
  end

  test "a rollback of something that is not a channel deploy changes nothing", %{
    projects: projects
  } do
    assert :ok = Rollout.rolled_back(projects["fusebox"], "some-other-hash")
    assert is_nil(ReleaseChannel.get().paused_at)
  end
end

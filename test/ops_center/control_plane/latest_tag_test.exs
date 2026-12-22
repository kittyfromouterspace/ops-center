defmodule OpsCenter.ControlPlane.LatestTagTest do
  @moduledoc """
  B-5140: a project whose branch is `latest` follows the newest release tag
  (release candidates included). A newer tag builds automatically; the swap
  waits for a person's approval.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.Policy
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.ControlPlane.LatestTag
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.BuildQueue
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Factory
  alias OpsCenter.Repo

  require Ash.Query

  defmodule StubLister do
    @moduledoc false
    def list(project) do
      case Application.get_env(:ops_center, :latest_tag_stub, %{}) do
        {:error, _} = error -> error
        tags -> {:ok, Map.get(tags, project.slug, %{})}
      end
    end
  end

  setup do
    Application.put_env(:ops_center, :latest_tag_lister, StubLister)

    on_exit(fn ->
      Application.delete_env(:ops_center, :latest_tag_lister)
      Application.delete_env(:ops_center, :latest_tag_stub)
    end)

    :ok
  end

  defp commit(n), do: String.pad_leading(to_string(n), 40, "c")
  defp hash(n), do: String.pad_leading(to_string(n), 64, "a")

  defp project!(attrs \\ %{}) do
    Factory.create!(:project, Map.merge(%{branch: "latest"}, attrs))
  end

  defp tags!(project, tags) do
    current = Application.get_env(:ops_center, :latest_tag_stub, %{})
    Application.put_env(:ops_center, :latest_tag_stub, Map.put(current, project.slug, tags))
  end

  defp intent(project) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read_one!(authorize?: false)
  end

  defp queued(project) do
    BuildQueue
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read!(authorize?: false)
  end

  defp ready!(project, n) do
    BuildArtifact.create!(
      %{project_id: project.id, artifact_hash: hash(n), source_ref: commit(n), status: :ready},
      authorize?: false
    )
  end

  defp proposals(project) do
    AgentActionProposal
    |> Ash.Query.filter(tool_name == "apply_tag" and scope_key == ^"latest/#{project.slug}")
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read!(authorize?: false)
  end

  defp reload(p), do: Ash.get!(AgentActionProposal, p.id, authorize?: false)

  describe "newest/1" do
    test "the newest release tag wins, release candidates included" do
      tags = %{
        "v1.0.0" => commit(1),
        "v1.1.0-rc.2" => commit(2),
        "v1.1.0-rc.10" => commit(3),
        "nightly" => commit(4),
        "v2.0.0-beta.1" => commit(5)
      }

      assert LatestTag.newest(tags) == {"v1.1.0-rc.10", commit(3)}
      assert LatestTag.newest(Map.put(tags, "v1.1.0", commit(6))) == {"v1.1.0", commit(6)}
      assert LatestTag.newest(%{"main" => commit(1)}) == nil
    end
  end

  describe "parse_ls_remote/1" do
    test "an annotated tag resolves to the commit it names" do
      out = """
      #{commit(9)}\trefs/tags/v1.0.0
      #{commit(1)}\trefs/tags/v1.0.0^{}
      #{commit(2)}\trefs/tags/v1.1.0-rc.1
      """

      assert LatestTag.parse_ls_remote(out) == %{
               "v1.0.0" => commit(1),
               "v1.1.0-rc.1" => commit(2)
             }
    end

    test "a deploy-key alias host is read as github.com" do
      assert LatestTag.ssh_url("git@github-app:org/app.git") == "git@github.com:org/app.git"
      assert LatestTag.ssh_url("git@github.com:org/app.git") == "git@github.com:org/app.git"
      assert LatestTag.ssh_url("https://github.com/org/app.git") == nil
    end
  end

  describe "poll" do
    test "a newer tag is queued as a build and the intent is pinned" do
      project = project!()
      tags!(project, %{"v1.0.0-rc.1" => commit(1), "v1.0.0-rc.2" => commit(2)})

      assert {:queued, "v1.0.0-rc.2"} = LatestTag.poll(project)

      assert [%{source_ref: sha, source_branch: "v1.0.0-rc.2"}] = queued(project)
      assert sha == commit(2)
      assert intent(project).version_pinned
      assert intent(project).desired_source_ref == commit(2)

      assert :current = LatestTag.poll(project)
      assert length(queued(project)) == 1
    end

    test "run/0 leaves fixed refs, platform and drain_when_idle projects alone" do
      fixed = project!(%{branch: "v1.0.0"})
      system = project!()
      Repo.query!("UPDATE projects SET system = true WHERE id = $1", [Ecto.UUID.dump!(system.id)])
      drain = project!(%{rollout_strategy: :drain_when_idle})
      followed = project!()

      for p <- [fixed, system, drain, followed], do: tags!(p, %{"v1.0.0" => commit(1)})

      LatestTag.run()

      assert queued(fixed) == []
      assert queued(system) == []
      assert queued(drain) == []
      assert [_] = queued(followed)
    end

    test "a tag listing that fails queues nothing" do
      project = project!()
      Application.put_env(:ops_center, :latest_tag_stub, {:error, "no deploy key"})

      assert {:error, "no deploy key"} = LatestTag.poll(project)
      assert queued(project) == []
    end
  end

  describe "the swap waits for approval" do
    setup do
      project = project!()
      tags!(project, %{"v1.0.0" => commit(1)})
      {:queued, _} = LatestTag.poll(project)
      %{project: project}
    end

    test "a ready build raises one approval and does not go live", %{project: project} do
      ready!(project, 1)

      assert intent(project).desired_version == nil
      assert [p] = proposals(project)
      assert p.status == :awaiting_approval
      assert p.tool_args["version"] == hash(1)
      assert p.tool_args["tag"] == "v1.0.0"
      assert p.proposed_action =~ "v1.0.0"
      assert Policy.approval_only?(p)
      assert Policy.approvable_proposal?(p)
    end

    test "a newer tag supersedes a pending approval", %{project: project} do
      ready!(project, 1)
      tags!(project, %{"v1.0.0" => commit(1), "v1.0.1" => commit(2)})
      {:queued, "v1.0.1"} = LatestTag.poll(project)
      ready!(project, 2)

      assert [old, new] = proposals(project)
      assert old.status == :rejected
      assert old.approval_reason =~ "v1.0.1"
      assert new.status == :awaiting_approval
    end

    test "a person's approval repins; the next run marks it executed", %{project: project} do
      ready!(project, 1)
      [p] = proposals(project)
      admin = Factory.create!(:admin, %{})
      {:ok, _} = Proposals.approve(p, "go", admin)

      LatestTag.run()

      assert intent(project).desired_version == hash(1)
      assert reload(p).status == :executed
      assert reload(p).outcome =~ "v1.0.0"
    end

    test "pending, rejected or policy-approved changes nothing", %{project: project} do
      ready!(project, 1)
      [p] = proposals(project)

      LatestTag.run()
      assert intent(project).desired_version == nil

      Repo.query!(
        "UPDATE agent_action_proposals SET status = 'approved', approved_by_email = $1 WHERE id = $2",
        [OpsCenter.Agent.AutoApprove.approver(), Ecto.UUID.dump!(p.id)]
      )

      LatestTag.run()
      assert intent(project).desired_version == nil

      Repo.query!("UPDATE agent_action_proposals SET status = 'rejected' WHERE id = $1", [
        Ecto.UUID.dump!(p.id)
      ])

      LatestTag.run()
      assert intent(project).desired_version == nil
      assert length(queued(project)) == 1
    end
  end

  describe "GitLsRemote.with_key/2 (B-5143)" do
    test "git gets the repaired key and the pinned hosts; both are gone afterwards" do
      key = OpsCenter.Test.FakePem.openssh_key()
      pasted = String.replace(key, "\n", " ")

      {key_file, seen} =
        LatestTag.GitLsRemote.with_key(pasted, fn [{"GIT_SSH_COMMAND", cmd}] ->
          [_, key_file] = Regex.run(~r/-i (\S+)/, cmd)
          [_, hosts] = Regex.run(~r/UserKnownHostsFile=(\S+)/, cmd)
          {key_file, {File.read!(key_file), File.read!(hosts) =~ "github.com ssh-ed25519"}}
        end)

      assert seen == {key, true}
      refute File.exists?(Path.dirname(key_file))
    end
  end
end

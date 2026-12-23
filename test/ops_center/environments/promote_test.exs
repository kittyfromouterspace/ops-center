defmodule OpsCenter.Environments.PromoteTest do
  @moduledoc """
  B-5262: promote a version test has run to live. Only a ready build that
  converged on test is promotable; a secret test has and live lacks blocks
  it; it goes through an approval-only proposal that only a person's
  approval applies (copy the build to live if needed, then repin live).
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.BuildArtifact
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Domain.SwapAttempt
  alias OpsCenter.Environments
  alias OpsCenter.Environments.Promote
  alias OpsCenter.Factory

  require Ash.Query

  @ran String.duplicate("a", 64)
  @never_ran String.duplicate("b", 64)
  @failed String.duplicate("c", 64)

  setup do
    admin = Factory.create!(:admin)
    server = Factory.create!(:server)

    test_env =
      Factory.create!(:project, %{
        slug: "shop_test",
        config: %{"QUEUE" => "default", "FEATURE_X" => "on"}
      })

    live = Factory.create!(:project, %{slug: "shop", config: %{"QUEUE" => "default"}})
    {:ok, _} = Environments.link("shop_test", "shop")

    for hash <- [@ran, @never_ran, @failed], do: artifact!(test_env, hash)
    swap!(test_env, server, @ran, :converged)
    swap!(test_env, server, @failed, :rolled_back)

    %{admin: admin, test_env: test_env, live: live}
  end

  defp artifact!(project, hash) do
    BuildArtifact.create!(
      %{
        project_id: project.id,
        artifact_hash: hash,
        artifact_kind: :tarball,
        source_ref: String.duplicate("f", 40),
        present_on_servers: ["alpha"],
        status: :ready
      },
      authorize?: false
    )
  end

  defp swap!(project, server, version, outcome) do
    SwapAttempt
    |> Ash.Changeset.for_create(
      :start,
      %{
        project_id: project.id,
        server_id: server.id,
        placement_name: "web",
        target_version: version
      },
      authorize?: false
    )
    |> Ash.create!()
    |> Ash.Changeset.for_update(:end_attempt, %{outcome: outcome}, authorize?: false)
    |> Ash.update!()
  end

  defp binding!(slug, env, active \\ true) do
    ContainerBinding
    |> Ash.Changeset.for_create(:create, %{
      project_slug: slug,
      env_var_name: env,
      secret_service: slug,
      secret_key: String.downcase(env),
      is_active: active
    })
    |> Ash.create!(authorize?: false)
  end

  defp desired(project) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read_one!(authorize?: false)
    |> Map.get(:desired_version)
  end

  describe "candidates/1" do
    test "only ready builds that converged on test", %{live: live} do
      assert [%{hash: @ran}] = Promote.candidates(live)
    end
  end

  describe "drift/1" do
    test "config keys and secrets test has and live lacks", %{live: live} do
      binding!("shop_test", "STRIPE_SECRET")
      binding!("shop_test", "MAILER_KEY")
      binding!("shop", "MAILER_KEY", false)

      drift = Promote.drift(live)
      assert drift.config_missing == ["FEATURE_X"]
      assert drift.bindings_missing == ["STRIPE_SECRET"]
      assert drift.bindings_inactive == ["MAILER_KEY"]
      assert drift.blocking?
    end

    test "platform secrets don't count; no drift doesn't block", %{live: live} do
      binding!("shop_test", "DB_PASSWORD")
      drift = Promote.drift(live)
      assert drift.bindings_missing == []
      refute drift.blocking?
    end
  end

  describe "request/3" do
    test "files an approval-only proposal for a promotable version", %{live: live, admin: admin} do
      assert {:ok, proposal} = Promote.request(live, @ran, admin)
      assert proposal.tool_name == "promote_to_live"
      assert proposal.status == :awaiting_approval
      assert proposal.tool_args["project"] == "shop"
      assert proposal.tool_args["version"] == @ran
      assert proposal.tool_args["requested_by"] == to_string(admin.email)
    end

    test "defaults to test's newest promotable version", %{live: live, admin: admin} do
      assert {:ok, %{tool_args: %{"version" => @ran}}} = Promote.request(live, nil, admin)
    end

    test "refuses a version test never ran, or rolled back", %{live: live, admin: admin} do
      assert {:error, msg} = Promote.request(live, @never_ran, admin)
      assert msg =~ "has not run"
      assert {:error, _} = Promote.request(live, @failed, admin)
    end

    test "a missing secret blocks", %{live: live, admin: admin} do
      binding!("shop_test", "STRIPE_SECRET")
      assert {:error, msg} = Promote.request(live, @ran, admin)
      assert msg =~ "STRIPE_SECRET"
    end

    test "refuses an unlinked project", %{admin: admin} do
      lone = Factory.create!(:project)
      assert {:error, msg} = Promote.request(lone, @ran, admin)
      assert msg =~ "linked"
    end
  end

  describe "apply_approved/0" do
    test "a person's approval copies the build to live and repins it", %{live: live, admin: admin} do
      {:ok, proposal} = Promote.request(live, @ran, admin)
      {:ok, _} = Proposals.approve(proposal, "ship it", admin)

      :ok = Promote.apply_approved()

      assert desired(live) == @ran

      assert {:ok, %{status: :ready, present_on_servers: ["alpha"]}} =
               BuildArtifact.for_hash(live.id, @ran, authorize?: false)

      assert Ash.get!(AgentActionProposal, proposal.id, authorize?: false).status == :executed
    end

    test "a policy auto-approval does nothing", %{live: live, admin: admin} do
      {:ok, proposal} = Promote.request(live, @ran, admin)

      Repo.query!(
        "UPDATE agent_action_proposals SET status = 'approved', approved_by_email = $1 WHERE id = $2",
        [AutoApprove.approver(), Ecto.UUID.dump!(proposal.id)]
      )

      :ok = Promote.apply_approved()
      refute desired(live) == @ran
    end
  end
end

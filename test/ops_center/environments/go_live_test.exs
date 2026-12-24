defmodule OpsCenter.Environments.GoLiveTest do
  @moduledoc """
  B-5261: a go-live (or add-test) plan is filed as an approval-only proposal
  by Ops Center, with the requester recorded, so the requester may approve it
  (owner decision 2026-12-23). Only a person's approval applies it; applying
  is idempotent.
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Agent.AutoApprove
  alias OpsCenter.Agent.Proposals
  alias OpsCenter.Domain.AgentActionProposal
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Environments.GoLive
  alias OpsCenter.Environments.Plan
  alias OpsCenter.Factory

  require Ash.Query

  setup do
    admin = Factory.create!(:admin)
    for name <- ["alpha", "beta"], do: Factory.create!(:server, %{name: name})

    test_env =
      Factory.create!(:project, %{
        slug: "shop_test",
        name: "Shop test",
        stack: :laravel,
        domain: "test.shop.example.org",
        domains: [],
        target_servers: ["alpha", "beta"],
        environment: :test,
        config: %{"APP_URL" => "https://test.shop.example.org"}
      })

    for {env, service, key} <- [
          {"DB_PASSWORD", "shop_test", "db_password"},
          {"STRIPE_SECRET", "shop_test", "stripe_secret"},
          {"MAIL_PASSWORD", "email/provider", "smtp_password"}
        ] do
      ContainerBinding
      |> Ash.Changeset.for_create(:create, %{
        project_slug: "shop_test",
        env_var_name: env,
        secret_service: service,
        secret_key: key,
        is_active: true
      })
      |> Ash.create!(authorize?: false)
    end

    %{admin: admin, test_env: test_env}
  end

  defp plan(test_env, opts \\ []), do: Plan.go_live(test_env, GoLive.bindings(test_env.slug), opts)

  defp by_slug(slug), do: Project |> Ash.Query.filter(slug == ^slug) |> Ash.read_one!(authorize?: false)

  defp bindings(slug), do: ContainerBinding |> Ash.Query.filter(project_slug == ^slug) |> Ash.read!(authorize?: false)

  defp reload(p), do: Ash.get!(AgentActionProposal, p.id, authorize?: false)

  describe "request/2" do
    test "files an approval-only go_live proposal, authored by Ops Center", %{
      admin: admin,
      test_env: t
    } do
      assert {:ok, proposal} = GoLive.request(plan(t, keep_shared: ["MAIL_PASSWORD"]), admin)

      assert proposal.tool_name == "go_live"
      assert proposal.status == :awaiting_approval
      assert proposal.created_by_user_id == nil
      assert proposal.tool_args["requested_by"] == to_string(admin.email)
      assert proposal.tool_args["plan"]["slug"] == "shop"
      assert proposal.proposed_action =~ "shop"
    end

    test "the requester may approve it", %{admin: admin, test_env: t} do
      {:ok, proposal} = GoLive.request(plan(t), admin)
      assert {:ok, %{status: :approved}} = Proposals.approve(proposal, "launch", admin)
    end

    test "refuses a plan with problems, and creates nothing", %{admin: admin, test_env: t} do
      assert {:error, message} = GoLive.request(plan(t, slug: "shop_test"), admin)
      assert message =~ "taken"

      assert AgentActionProposal
             |> Ash.Query.filter(tool_name == "go_live")
             |> Ash.read!(authorize?: false) == []
    end

    test "a new request supersedes a pending one for the same project", %{
      admin: admin,
      test_env: t
    } do
      {:ok, first} = GoLive.request(plan(t), admin)
      {:ok, _second} = GoLive.request(plan(t, memory_mb: 2048), admin)
      assert reload(first).status == :rejected
    end
  end

  describe "apply_approved/0" do
    test "a person's approval creates, configures and links live", %{admin: admin, test_env: t} do
      {:ok, proposal} = GoLive.request(plan(t, keep_shared: ["MAIL_PASSWORD"]), admin)
      {:ok, _} = Proposals.approve(proposal, "launch", admin)

      assert :ok = GoLive.apply_approved()

      live = by_slug("shop")
      assert live.environment == :live
      assert live.environment_of == "shop_test"
      assert live.artifact_source_slug == "shop_test"
      assert live.domain == "shop.example.org"
      assert live.target_servers == ["alpha", "beta"]
      assert live.config["APP_URL"] == "https://shop.example.org"
      assert live.provisioned in [false, nil]

      by_env = Map.new(bindings("shop"), &{&1.env_var_name, &1})
      refute Map.has_key?(by_env, "DB_PASSWORD")

      assert %{secret_service: "shop", secret_key: "stripe_secret", is_active: false} =
               by_env["STRIPE_SECRET"]

      assert %{secret_service: "email/provider", is_active: true} = by_env["MAIL_PASSWORD"]

      executed = reload(proposal)
      assert executed.status == :executed
      assert executed.outcome =~ "provision"
    end

    test "is idempotent", %{admin: admin, test_env: t} do
      {:ok, proposal} = GoLive.request(plan(t), admin)
      {:ok, _} = Proposals.approve(proposal, "launch", admin)
      :ok = GoLive.apply_approved()
      assert {:ok, _} = GoLive.execute(Plan.from_args(proposal.tool_args["plan"]))
      assert length(bindings("shop")) == 2
    end

    test "a policy auto-approval applies nothing", %{admin: admin, test_env: t} do
      {:ok, proposal} = GoLive.request(plan(t), admin)

      Repo.query!(
        "UPDATE agent_action_proposals SET status = 'approved', approved_by_email = $1 WHERE id = $2",
        [AutoApprove.approver(), Ecto.UUID.dump!(proposal.id)]
      )

      :ok = GoLive.apply_approved()
      assert by_slug("shop") == nil
    end

    test "add_test creates a test project for a live-only project and links it", %{admin: admin} do
      live =
        Factory.create!(:project, %{
          slug: "blog",
          name: "Blog",
          stack: :laravel,
          domain: "blog.example.org",
          domains: [],
          target_servers: ["alpha", "beta"],
          environment: :live
        })

      plan = Plan.add_test(live, GoLive.bindings("blog"))
      {:ok, proposal} = GoLive.request(plan, admin)
      {:ok, _} = Proposals.approve(proposal, "add test", admin)
      :ok = GoLive.apply_approved()

      test_env = by_slug("blog_test")
      assert test_env.environment == :test
      assert test_env.domain == "test.blog.example.org"
      assert test_env.target_servers == ["alpha"]
      assert by_slug("blog").environment_of == "blog_test"
    end
  end
end

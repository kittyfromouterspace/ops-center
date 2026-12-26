defmodule OpsCenterWeb.MissionRepoChangeTest do
  @moduledoc "B-30: a platform admin changes repo and branch on the project page, after a fresh TOTP."
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Agent.Policy
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectMembership
  alias OpsCenter.Factory

  setup do
    project =
      Factory.create!(:project, %{
        slug: "b30-ui-#{System.unique_integer([:positive])}",
        repo: "owner/old",
        branch: "main"
      })

    %{project: project}
  end

  defp open(conn, project) do
    {:ok, view, _} = live(conn, ~p"/missions/#{project.slug}?tab=settings")
    OpsCenterWeb.LiveAwait.await_tab(view, :settings_team)
    view
  end

  defp review(view, repo, branch) do
    view
    |> form("#repo-form", source: %{repo: repo, branch: branch})
    |> render_submit()
  end

  test "review shows old and new and that nothing deploys; confirm saves", %{
    conn: conn,
    project: p
  } do
    view = conn |> log_in_user_confirmed(Factory.create!(:admin)) |> open(p)

    html = review(view, "git@github.com:owner/new.git", "release")
    assert html =~ "owner/old"
    assert html =~ "git@github.com:owner/new.git"
    assert html =~ "does not deploy"

    html = view |> element("#repo-confirm") |> render_click()
    assert html =~ "deploy key and webhook"

    assert %{repo: "git@github.com:owner/new.git", branch: "release"} =
             Project.get!(p.id, authorize?: false)
  end

  test "confirm without a fresh TOTP asks for a code and saves nothing", %{conn: conn, project: p} do
    admin = Factory.create!(:admin)

    admin =
      admin
      |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: NimbleTOTP.secret()}, authorize?: false)
      |> Ash.update!(authorize?: false)

    view = conn |> log_in_user(admin) |> open(p)
    review(view, "owner/new", "main")

    # B-5393: the page asks for the code in place.
    view |> element("#repo-confirm") |> render_click()
    assert has_element?(view, "#step-up-prompt")
    assert %{repo: "owner/old"} = Project.get!(p.id, authorize?: false)
  end

  test "an address with a token is refused and not shown back", %{conn: conn, project: p} do
    view = conn |> log_in_user_confirmed(Factory.create!(:admin)) |> open(p)

    html = review(view, "https://ghp_tok123456@github.com/owner/new.git", "main")
    assert html =~ "login or token"
    refute html =~ "ghp_tok123456"
    refute has_element?(view, "#repo-confirm")
  end

  test "a project owner who isn't a platform admin has no source form", %{conn: conn, project: p} do
    owner = Factory.create!(:user)

    ProjectMembership.add_member!(%{project_id: p.id, user_id: owner.id, role: :owner},
      authorize?: false
    )

    view = conn |> log_in_user_confirmed(owner) |> open(p)

    refute has_element?(view, "#repo-form")
    render_hook(view, "review_repo", %{"source" => %{"repo" => "owner/new", "branch" => "main"}})
    refute has_element?(view, "#repo-confirm")
  end

  test "a system project has no source form", %{conn: conn} do
    p =
      Factory.create!(:project, %{
        slug: "b30-sys-#{System.unique_integer([:positive])}"
      })

    # `system` is not settable through the actions (Bootstrap.register_platform sets it).
    OpsCenter.Repo.query!("UPDATE projects SET system = true WHERE id = $1", [
      Ecto.UUID.dump!(p.id)
    ])

    view = conn |> log_in_user_confirmed(Factory.create!(:admin)) |> open(p)
    refute has_element?(view, "#repo-form")
  end

  test "confirm_repo is a step-up event and update_project stays forbidden to agents" do
    assert "confirm_repo" in OpsCenterWeb.StepUp.guarded()[OpsCenterWeb.MissionLive]
    refute Policy.mcp_tool_allowed?(:update_project)
    assert Policy.classify_proposal(:update_project).status == :rejected
  end
end

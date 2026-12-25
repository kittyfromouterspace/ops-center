defmodule OpsCenter.EnvironmentsTest do
  @moduledoc """
  B-5260: a project can be a test or a live environment, and a live project
  can be linked to its test project (B-5259 design).
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.ProjectIntent
  alias OpsCenter.Environments
  alias OpsCenter.Factory

  require Ash.Query

  defp project!(attrs \\ %{}), do: Factory.create!(:project, attrs)

  defp update_project(project, attrs) do
    project |> Ash.Changeset.for_update(:update, attrs, authorize?: false) |> Ash.update()
  end

  defp reload(project), do: Ash.get!(Project, project.id, authorize?: false)

  defp intent(project) do
    ProjectIntent
    |> Ash.Query.filter(project_id == ^project.id)
    |> Ash.read_one!(authorize?: false)
  end

  describe "Project.environment" do
    test "is nil by default, so existing projects are unchanged" do
      project = project!()
      assert project.environment == nil
      assert project.environment_of == nil
    end

    test "accepts :test and :live" do
      assert {:ok, %{environment: :test}} = update_project(project!(), %{environment: :test})
      assert {:ok, %{environment: :live}} = update_project(project!(), %{environment: :live})
    end

    test "a live project may exist without a test project" do
      assert {:ok, live} = update_project(project!(), %{environment: :live})
      assert live.environment_of == nil
    end

    test "environment_of is only allowed on a live project" do
      test_env = project!(%{environment: :test})

      assert {:error, error} =
               update_project(project!(), %{environment: :test, environment_of: test_env.slug})

      assert Exception.message(error) =~ "environment_of"

      assert {:error, _} = update_project(project!(), %{environment_of: test_env.slug})
    end

    test "environment_of must name an existing test project" do
      assert {:error, error} =
               update_project(project!(), %{environment: :live, environment_of: "no-such-project"})

      assert Exception.message(error) =~ "environment_of"

      other_live = project!(%{environment: :live})

      assert {:error, _} =
               update_project(project!(), %{environment: :live, environment_of: other_live.slug})

      untyped = project!()

      assert {:error, _} =
               update_project(project!(), %{environment: :live, environment_of: untyped.slug})
    end

    test "a project can't be its own environment" do
      project = project!()

      assert {:error, _} =
               update_project(project, %{environment: :live, environment_of: project.slug})
    end

    test "a test project has at most one live project" do
      test_env = project!(%{environment: :test})

      assert {:ok, _} =
               update_project(project!(), %{environment: :live, environment_of: test_env.slug})

      assert {:error, _} =
               update_project(project!(), %{environment: :live, environment_of: test_env.slug})
    end

    test "a linked test project can't stop being a test project" do
      test_env = project!(%{environment: :test})
      {:ok, _} = update_project(project!(), %{environment: :live, environment_of: test_env.slug})

      assert {:error, error} = update_project(test_env, %{environment: nil})
      assert Exception.message(error) =~ "environment"
    end
  end

  describe "link/2" do
    test "links a test and a live project and makes test the build source" do
      test_env = project!()
      live = project!()

      assert {:ok, %{test: t, live: l}} = Environments.link(test_env.slug, live.slug)

      assert t.environment == :test
      assert l.environment == :live
      assert l.environment_of == test_env.slug
      assert l.artifact_source_slug == test_env.slug
      assert intent(live).version_pinned == true

      assert reload(test_env).artifact_source_slug == nil
    end

    test "is idempotent" do
      test_env = project!()
      live = project!()
      assert {:ok, _} = Environments.link(test_env.slug, live.slug)
      assert {:ok, _} = Environments.link(test_env.slug, live.slug)
    end

    test "refuses a project that is already the other environment" do
      test_env = project!(%{environment: :live})
      live = project!()
      assert {:error, message} = Environments.link(test_env.slug, live.slug)
      assert message =~ "live"
    end

    test "refuses a test project that already has another live project" do
      test_env = project!()
      {:ok, _} = Environments.link(test_env.slug, project!().slug)
      assert {:error, message} = Environments.link(test_env.slug, project!().slug)
      assert message =~ "already"
    end

    test "refuses a live project that builds from somewhere else" do
      source = project!()
      live = project!(%{artifact_source_slug: source.slug})
      assert {:error, message} = Environments.link(project!().slug, live.slug)
      assert message =~ "artifact_source_slug"
    end

    test "refuses the same project twice and unknown slugs" do
      project = project!()
      assert {:error, _} = Environments.link(project.slug, project.slug)
      assert {:error, message} = Environments.link("nope", project.slug)
      assert message =~ "nope"
    end
  end

  # B-64: the test project's env names its live twin (OPS_CENTER_ENV_PAIR), so
  # linking and unlinking must recompute the test side's hash, not only the
  # live side's (link updates test before live points at it).
  describe "B-64: the test project's config hash follows the link" do
    alias OpsCenter.ControlPlane.ConfigHash

    defp intent!(project) do
      ProjectIntent
      |> Ash.Changeset.for_create(:create, %{project_id: project.id}, authorize?: false)
      |> Ash.create!()
    end

    defp hash_in_sync?(project) do
      {:ok, hash} = ConfigHash.compute(reload(project))
      intent(project).desired_config_hash == hash
    end

    test "link and unlink leave the test project's intent hash current" do
      test_env = project!(%{target_servers: ["server4"]})
      live = project!(%{target_servers: ["server4"]})
      intent!(test_env)

      {:ok, _} = Environments.link(test_env.slug, live.slug)
      assert hash_in_sync?(test_env)
      linked = intent(test_env).desired_config_hash

      {:ok, _} = Environments.unlink(live.slug)
      assert hash_in_sync?(test_env)
      refute intent(test_env).desired_config_hash == linked
    end
  end

  describe "unlink/1" do
    test "clears the link and the build source; both keep their environment" do
      test_env = project!()
      live = project!()
      {:ok, _} = Environments.link(test_env.slug, live.slug)

      assert {:ok, %{test: t, live: l}} = Environments.unlink(live.slug)
      assert l.environment == :live
      assert l.environment_of == nil
      assert l.artifact_source_slug == nil
      assert t.environment == :test
    end

    test "refuses a project that isn't a linked live project" do
      assert {:error, _} = Environments.unlink(project!().slug)
    end
  end

  describe "pair/1" do
    test "resolves from either slug" do
      test_env = project!()
      live = project!()
      {:ok, _} = Environments.link(test_env.slug, live.slug)

      for slug <- [test_env.slug, live.slug] do
        assert {:ok, %{test: %{id: tid}, live: %{id: lid}}} = Environments.pair(slug)
        assert tid == test_env.id
        assert lid == live.id
      end
    end

    test "a lone test project has no live side, a lone live project no test side" do
      t = project!(%{environment: :test})
      l = project!(%{environment: :live})

      assert {:ok, %{test: %{id: tid}, live: nil}} = Environments.pair(t.slug)
      assert tid == t.id
      assert {:ok, %{test: nil, live: %{id: lid}}} = Environments.pair(l.slug)
      assert lid == l.id
    end

    test "a project without an environment is reported as such" do
      project = project!()
      assert {:ok, %{test: nil, live: nil, single: %{id: id}}} = Environments.pair(project.slug)
      assert id == project.id
    end

    test "unknown slug" do
      assert {:error, :not_found} = Environments.pair("nope")
    end
  end
end

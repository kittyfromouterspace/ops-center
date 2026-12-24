defmodule OpsCenter.ControlPlane.EnvBuilderEnvironmentTest do
  @moduledoc """
  B-57: the rendered APP_ENV follows the project's environment (B-5260).
  A test project runs as "staging", so framework-native guards such as
  Laravel's `->environments(['production'])` keep production-only work off it.
  Live and unset projects are byte-identical to before.
  """
  use OpsCenter.DataCase, async: false

  alias Ash.Error.Invalid
  alias OpsCenter.ControlPlane.ConfigHash
  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Factory

  defp project!(stack, attrs \\ %{}) do
    Factory.create!(
      :project,
      Map.merge(
        %{
          slug: "envp-#{System.unique_integer([:positive])}",
          stack: stack,
          database_name: "appdb",
          domain: "app.example.org",
          config: %{}
        },
        attrs
      )
    )
  end

  for stack <- [:laravel, :php_plain] do
    describe "#{stack}" do
      test "a test project renders APP_ENV=staging" do
        p = project!(unquote(stack), %{environment: :test})
        assert EnvBuilder.platform_env_map(p, "server4")["APP_ENV"] == "staging"
      end

      test "a live project renders APP_ENV=production" do
        p = project!(unquote(stack), %{environment: :live})
        assert EnvBuilder.platform_env_map(p, "server4")["APP_ENV"] == "production"
      end

      test "a project without an environment renders APP_ENV=production" do
        p = project!(unquote(stack))
        assert EnvBuilder.platform_env_map(p, "server4")["APP_ENV"] == "production"
      end

      test "APP_ENV in project.config does not override the derived value" do
        p = project!(unquote(stack), %{config: %{"APP_ENV" => "local"}})
        assert EnvBuilder.platform_env_map(p, "server4")["APP_ENV"] == "production"

        t = project!(unquote(stack), %{environment: :test, config: %{"APP_ENV" => "local"}})
        assert EnvBuilder.platform_env_map(t, "server4")["APP_ENV"] == "staging"
      end
    end
  end

  describe "custom test environment name" do
    test "a test project with app_environment_name renders that name" do
      p = project!(:laravel, %{environment: :test, app_environment_name: "stage"})
      assert EnvBuilder.platform_env_map(p, "server4")["APP_ENV"] == "stage"
    end

    test "the name changes desired_config_hash" do
      p = project!(:laravel, %{environment: :test})
      refute ConfigHash.compute(p) == ConfigHash.compute(%{p | app_environment_name: "stage"})
    end

    test "invalid names are refused" do
      for bad <- ["Stage", "1stage", "stage env", "st;age", String.duplicate("a", 33)] do
        assert_raise Invalid, fn ->
          project!(:laravel, %{environment: :test, app_environment_name: bad})
        end
      end
    end

    test "the name is refused on live and unset projects" do
      assert_raise Invalid, fn ->
        project!(:laravel, %{environment: :live, app_environment_name: "stage"})
      end

      assert_raise Invalid, fn ->
        project!(:laravel, %{app_environment_name: "stage"})
      end
    end
  end

  test "nextjs keeps NODE_ENV=production in a test project" do
    p = project!(:nextjs, %{environment: :test})
    assert EnvBuilder.platform_env_map(p, "server4")["NODE_ENV"] == "production"
  end

  describe "live and unset projects" do
    # B-26: they differ only in OPS_CENTER_STAGE (unset counts as test).
    test "a live project's env map equals the same project's without an environment, but for the stage" do
      for stack <- [:laravel, :php_plain, :nextjs, :phoenix] do
        p = project!(stack)
        live = EnvBuilder.platform_env_map(%{p | environment: :live}, "server4")
        unset = EnvBuilder.platform_env_map(p, "server4")

        assert {live["OPS_CENTER_STAGE"], unset["OPS_CENTER_STAGE"]} == {"production", "test"}
        assert Map.delete(live, "OPS_CENTER_STAGE") == Map.delete(unset, "OPS_CENTER_STAGE")
      end
    end

    test "only APP_ENV differs between a test project and the same project unset" do
      p = project!(:laravel)
      unset = EnvBuilder.platform_env_map(p, "server4")
      test = EnvBuilder.platform_env_map(%{p | environment: :test}, "server4")

      assert Map.keys(unset) == Map.keys(test)
      assert Map.delete(unset, "APP_ENV") == Map.delete(test, "APP_ENV")
    end

    test "switching a project to test changes desired_config_hash; back to live restores it" do
      p = project!(:laravel, %{environment: :live})
      before = ConfigHash.compute(p)

      test_p = %{p | environment: :test}
      as_test = ConfigHash.compute(test_p)
      back = ConfigHash.compute(%{test_p | environment: :live})

      refute as_test == before
      assert back == before
    end
  end
end

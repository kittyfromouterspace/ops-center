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

    # B-64: a test project also gets OPS_CENTER_ENVIRONMENT=test.
    test "only APP_ENV and OPS_CENTER_ENVIRONMENT differ between a test project and the same project unset" do
      p = project!(:laravel)
      unset = EnvBuilder.platform_env_map(p, "server4")
      test = EnvBuilder.platform_env_map(%{p | environment: :test}, "server4")

      assert Map.keys(test) -- Map.keys(unset) == ["OPS_CENTER_ENVIRONMENT"]

      assert Map.delete(unset, "APP_ENV") ==
               test |> Map.delete("APP_ENV") |> Map.delete("OPS_CENTER_ENVIRONMENT")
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

  describe "B-64: OPS_CENTER_ENVIRONMENT and OPS_CENTER_ENV_PAIR" do
    alias OpsCenter.Environments

    @b64_keys ["OPS_CENTER_ENVIRONMENT", "OPS_CENTER_ENV_PAIR"]

    test "a test project without a live twin gets its environment and no pair" do
      for stack <- [:laravel, :nextjs, :phoenix, :flask] do
        env = EnvBuilder.platform_env_map(project!(stack, %{environment: :test}), "server4")
        assert env["OPS_CENTER_ENVIRONMENT"] == "test"
        refute Map.has_key?(env, "OPS_CENTER_ENV_PAIR")
      end
    end

    test "both members of a linked pair get their environment and the live slug as the pair" do
      t = project!(:laravel, %{environment: :test})
      l = project!(:laravel)
      {:ok, %{test: t, live: l}} = Environments.link(t.slug, l.slug)

      test_env = EnvBuilder.platform_env_map(t, "server4")
      live_env = EnvBuilder.platform_env_map(l, "server4")

      assert {test_env["OPS_CENTER_ENVIRONMENT"], test_env["OPS_CENTER_ENV_PAIR"]} ==
               {"test", l.slug}

      assert {live_env["OPS_CENTER_ENVIRONMENT"], live_env["OPS_CENTER_ENV_PAIR"]} ==
               {"live", l.slug}

      # build_map (the env file) carries the same values.
      assert EnvBuilder.build_map(t, "server4")["OPS_CENTER_ENV_PAIR"] == l.slug
    end

    test "unset and unlinked live projects get neither key, so their hash is unchanged" do
      for stack <- [:laravel, :php_plain, :nextjs, :phoenix] do
        unset = project!(stack, %{target_servers: ["server4"]})
        live = project!(stack, %{environment: :live, target_servers: ["server4"]})

        for p <- [unset, live] do
          env = EnvBuilder.platform_env_map(p, "server4")
          assert Map.take(env, @b64_keys) == %{}
          assert Map.take(EnvBuilder.build_map(p, "server4"), @b64_keys) == %{}
        end
      end
    end

    test "project.config can't override either key" do
      p =
        project!(:laravel, %{
          environment: :test,
          config: %{"OPS_CENTER_ENVIRONMENT" => "live", "OPS_CENTER_ENV_PAIR" => "other"}
        })

      env = EnvBuilder.platform_env_map(p, "server4")
      assert env["OPS_CENTER_ENVIRONMENT"] == "test"
      refute Map.has_key?(env, "OPS_CENTER_ENV_PAIR")

      unset = project!(:laravel, %{config: %{"OPS_CENTER_ENVIRONMENT" => "live"}})
      refute Map.has_key?(EnvBuilder.platform_env_map(unset, "server4"), "OPS_CENTER_ENVIRONMENT")
    end

    test "marking a project test moves desired_config_hash; linking moves the live side's" do
      p = project!(:nextjs, %{target_servers: ["server4"]})
      refute ConfigHash.compute(p) == ConfigHash.compute(%{p | environment: :test})

      t = project!(:nextjs, %{environment: :test, target_servers: ["server4"]})
      l = project!(:nextjs, %{environment: :live, target_servers: ["server4"]})
      before = ConfigHash.compute(l)
      {:ok, %{live: l}} = Environments.link(t.slug, l.slug)
      refute ConfigHash.compute(l) == before
    end
  end
end

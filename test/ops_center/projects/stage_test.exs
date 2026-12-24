defmodule OpsCenter.Projects.StageTest do
  @moduledoc """
  B-26 part B: every app learns whether it is a test site. Only a project
  marked live (or a platform project) is production; unset counts as test,
  so a forgotten setting shows a banner instead of a test site passing for
  the real one (owner decision 2026-12-24).
  """
  use OpsCenter.DataCase, async: false

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.HAProxyConfigSync
  alias OpsCenter.Projects.Stage

  test "live and platform projects are production; test and unset are test" do
    assert Stage.of(%{environment: :live, system: false}) == "production"
    assert Stage.of(%{environment: nil, system: true}) == "production"
    assert Stage.of(%{environment: :test, system: false}) == "test"
    assert Stage.of(%{environment: nil, system: false}) == "test"
    assert Stage.of(%{environment: nil}) == "test"
  end

  for stack <- [:laravel, :php_plain, :nextjs, :phoenix, :flask, :static] do
    test "#{stack}: OPS_CENTER_STAGE is rendered and project.config can't override it" do
      base = %{stack: unquote(stack), domain: "app.example.org", database_name: "appdb"}

      unset =
        Factory.create!(
          :project,
          Map.merge(base, %{
            slug: "st-#{System.unique_integer([:positive])}",
            config: %{"OPS_CENTER_STAGE" => "production"}
          })
        )

      live =
        Factory.create!(
          :project,
          Map.merge(base, %{slug: "st-#{System.unique_integer([:positive])}", environment: :live})
        )

      assert EnvBuilder.platform_env_map(unset, "server4")["OPS_CENTER_STAGE"] == "test"
      assert EnvBuilder.platform_env_map(live, "server4")["OPS_CENTER_STAGE"] == "production"
    end
  end

  test "the edge's live map lists the backends of live and platform projects only" do
    projects = [
      %{slug: "shop", environment: :live, system: false},
      %{slug: "shop_test", environment: :test, system: false},
      %{slug: "blog", environment: nil, system: false},
      %{slug: "ops_center", environment: nil, system: true}
    ]

    assert HAProxyConfigSync.stage_live_pairs(projects) == [
             {"be_shop", "live"},
             {"be_ops_center", "live"}
           ]
  end

  test "the live map is one of the maps synced to every edge, in both edge models" do
    Factory.create!(:project, %{
      slug: "st-live-#{System.unique_integer([:positive])}",
      environment: :live
    })

    maps = Map.new(HAProxyConfigSync.desired_maps())
    assert {:ok, pairs} = Map.fetch(maps, HAProxyConfigSync.stage_live_map_file())
    assert Enum.any?(pairs, fn {be, "live"} -> String.starts_with?(be, "be_st-live-") end)
  end
end

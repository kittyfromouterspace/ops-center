defmodule OpsCenter.Environments.PlanTest do
  @moduledoc "B-5261: deriving a live setup from test (and a test setup from live)."
  use ExUnit.Case, async: true

  alias OpsCenter.Environments.Plan

  defp test_project(overrides \\ %{}) do
    Map.merge(
      %{
        slug: "shop_test",
        name: "Shop test",
        repo: "git@github.com:example-org/shop.git",
        branch: "main",
        stack: :laravel,
        port: 8080,
        domain: "test.shop.example.org",
        domains: ["test.www.shop.example.org"],
        target_servers: ["alpha", "beta"],
        memory_mb: 1024,
        cpu_units: 1,
        environment: :test,
        environment_of: nil,
        config: %{
          "APP_ENV" => "staging",
          "APP_URL" => "https://test.shop.example.org",
          "CORS_ORIGINS" => "https://test.shop.example.org,https://test.www.shop.example.org",
          "QUEUE" => "default"
        }
      },
      overrides
    )
  end

  defp binding(env, service, key), do: %{env_var_name: env, secret_service: service, secret_key: key, is_active: true}

  defp bindings do
    [
      binding("DB_PASSWORD", "shop_test", "db_password"),
      binding("SECRET_KEY_BASE", "shop_test", "secret_key_base"),
      binding("STRIPE_SECRET", "shop_test", "stripe_secret"),
      binding("MAIL_PASSWORD", "email/provider", "smtp_password")
    ]
  end

  describe "go_live/3" do
    test "slug and name drop the test suffix" do
      plan = Plan.go_live(test_project(), bindings())
      assert plan.slug == "shop"
      assert plan.name == "Shop"
      assert plan.environment_of == "shop_test"

      plan = Plan.go_live(test_project(%{slug: "shop", name: "Shop"}), bindings())
      assert plan.slug == "shop_live"
      assert plan.name == "Shop"

      assert Plan.go_live(test_project(%{slug: "shop-test"}), []).slug == "shop"
    end

    test "domains lose a leading test." do
      plan = Plan.go_live(test_project(), bindings())
      assert plan.domain == "shop.example.org"
      assert plan.domains == ["www.shop.example.org"]
    end

    test "servers, memory, CPUs and the build setup come from test" do
      plan = Plan.go_live(test_project(), bindings())
      assert plan.target_servers == ["alpha", "beta"]
      assert plan.memory_mb == 1024
      assert plan.cpu_units == 1
      assert plan.repo == "git@github.com:example-org/shop.git"
      assert plan.stack == :laravel
      assert plan.port == 8080
    end

    test "config is copied, and values naming a test domain point at live" do
      plan = Plan.go_live(test_project(), bindings())
      assert plan.config["APP_URL"] == "https://shop.example.org"

      assert plan.config["CORS_ORIGINS"] ==
               "https://shop.example.org,https://www.shop.example.org"

      assert plan.config["QUEUE"] == "default"
      assert plan.config["APP_ENV"] == "staging"
      assert Enum.sort(plan.rewritten_config) == ["APP_URL", "CORS_ORIGINS"]
    end

    test "platform secrets are left to provisioning; app secrets are new and staged" do
      plan = Plan.go_live(test_project(), bindings())

      assert "DB_PASSWORD" in plan.platform_secrets
      assert "SECRET_KEY_BASE" in plan.platform_secrets

      stripe = Enum.find(plan.bindings, &(&1.env_var_name == "STRIPE_SECRET"))
      assert stripe.secret_service == "shop"
      assert stripe.secret_key == "stripe_secret"
      assert stripe.mode == :new

      refute Enum.any?(plan.bindings, &(&1.env_var_name == "DB_PASSWORD"))
    end

    test "a shared-service binding is new unless kept shared" do
      mail = fn plan -> Enum.find(plan.bindings, &(&1.env_var_name == "MAIL_PASSWORD")) end

      plan = Plan.go_live(test_project(), bindings())
      assert %{mode: :new, secret_service: "shop", secret_key: "smtp_password"} = mail.(plan)

      plan = Plan.go_live(test_project(), bindings(), keep_shared: ["MAIL_PASSWORD"])

      assert %{mode: :shared, secret_service: "email/provider", secret_key: "smtp_password"} =
               mail.(plan)
    end

    test "edits override the defaults" do
      plan =
        Plan.go_live(test_project(), bindings(),
          slug: "shop_prod",
          domain: "shop.example.com",
          domains: [],
          target_servers: ["beta", "gamma"],
          memory_mb: 2048,
          config: %{"APP_ENV" => "production"}
        )

      assert plan.slug == "shop_prod"
      assert plan.domain == "shop.example.com"
      assert plan.domains == []
      assert plan.target_servers == ["beta", "gamma"]
      assert plan.memory_mb == 2048
      assert plan.config["APP_ENV"] == "production"
      assert plan.config["QUEUE"] == "default"
    end
  end

  describe "add_test/3" do
    defp live_project do
      test_project(%{
        slug: "shop",
        name: "Shop",
        environment: :live,
        domain: "shop.example.org",
        domains: ["www.shop.example.org"],
        target_servers: ["alpha", "beta"],
        memory_mb: 2048,
        config: %{"APP_URL" => "https://shop.example.org"}
      })
    end

    test "prepends test. and runs one instance" do
      plan = Plan.add_test(live_project(), [binding("STRIPE_SECRET", "shop", "stripe_secret")])
      assert plan.slug == "shop_test"
      assert plan.name == "Shop test"
      assert plan.domain == "test.shop.example.org"
      assert plan.domains == ["test.www.shop.example.org"]
      assert plan.target_servers == ["alpha"]
      assert plan.config["APP_URL"] == "https://test.shop.example.org"

      assert [%{env_var_name: "STRIPE_SECRET", secret_service: "shop_test", mode: :new}] =
               plan.bindings

      assert plan.live_slug == "shop"
    end

    test "a live slug ending in _live gives a _test slug" do
      assert (live_project() |> Map.put(:slug, "shop_live") |> Plan.add_test([])).slug ==
               "shop_test"
    end
  end

  describe "check/2" do
    test "a good plan has no problems and no warnings" do
      plan = Plan.go_live(test_project(), bindings())

      assert {[], []} ==
               Plan.check(plan,
                 existing_slugs: ["shop_test"],
                 test_domains: ["test.shop.example.org"]
               )
    end

    test "a taken slug or a domain test already serves is a problem" do
      plan =
        Plan.go_live(test_project(), bindings(),
          slug: "shop_test",
          domain: "test.shop.example.org"
        )

      {problems, _} =
        Plan.check(plan, existing_slugs: ["shop_test"], test_domains: ["test.shop.example.org"])

      assert Enum.any?(problems, &(&1 =~ "shop_test"))
      assert Enum.any?(problems, &(&1 =~ "test.shop.example.org"))
    end

    test "no servers is a problem; two instances on one server is a warning" do
      plan = Plan.go_live(test_project(), bindings(), target_servers: [])
      {problems, _} = Plan.check(plan, existing_slugs: [], test_domains: [])
      assert Enum.any?(problems, &(&1 =~ "server"))

      plan = Plan.go_live(test_project(), bindings(), target_servers: ["alpha"])
      {[], warnings} = Plan.check(plan, existing_slugs: [], test_domains: [])
      assert Enum.any?(warnings, &(&1 =~ "one server"))
    end

    test "an invalid slug is a problem" do
      plan = Plan.go_live(test_project(), bindings(), slug: "Shop Live")
      {problems, _} = Plan.check(plan, existing_slugs: [], test_domains: [])
      assert Enum.any?(problems, &(&1 =~ "slug"))
    end
  end

  test "to_args/from_args round-trips through JSON (proposal tool_args)" do
    plan = Plan.go_live(test_project(), bindings(), keep_shared: ["MAIL_PASSWORD"])
    args = plan |> Plan.to_args() |> Jason.encode!() |> Jason.decode!()
    assert Plan.from_args(args) == plan
  end
end

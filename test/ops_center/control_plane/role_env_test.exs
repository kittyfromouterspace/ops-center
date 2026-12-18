defmodule OpsCenter.ControlPlane.RoleEnvTest do
  use ExUnit.Case, async: true

  alias OpsCenter.ControlPlane.RoleEnv

  describe "put_role/3 and put_caps/3" do
    test "emit the generic APP_ROLE / APP_CAPS names only by default" do
      env = %{} |> RoleEnv.put_role("build") |> RoleEnv.put_caps("index,parse")

      assert env == %{"APP_ROLE" => "build", "APP_CAPS" => "index,parse"}
    end

    test "dual-emit the legacy names when asked" do
      env =
        %{}
        |> RoleEnv.put_role("web", legacy_names: ["MARKETPLACE_ROLE"])
        |> RoleEnv.put_caps("index", legacy_names: ["MARKETPLACE_CAPS"])

      assert env == %{
               "APP_ROLE" => "web",
               "MARKETPLACE_ROLE" => "web",
               "APP_CAPS" => "index",
               "MARKETPLACE_CAPS" => "index"
             }
    end

    test "nil leaves the env untouched" do
      assert RoleEnv.put_role(%{"A" => "1"}, nil) == %{"A" => "1"}
      assert RoleEnv.put_caps(%{"A" => "1"}, nil) == %{"A" => "1"}
    end
  end

  describe "role_from_config/1" do
    test "prefers APP_ROLE, accepts a configured legacy key, else nil" do
      assert RoleEnv.role_from_config(%{"APP_ROLE" => "ingest"}) == "ingest"

      assert RoleEnv.role_from_config(%{"OLD_ROLE" => "web"}, legacy_names: ["OLD_ROLE"]) ==
               "web"

      assert RoleEnv.role_from_config(%{"OLD_ROLE" => "web"}) == nil
      assert RoleEnv.role_from_config(nil) == nil
    end
  end

  test "the legacy names default to none (config :ops_center, :legacy_role_env)" do
    assert RoleEnv.legacy_role_names() == []
    assert RoleEnv.legacy_caps_names() == []
  end
end

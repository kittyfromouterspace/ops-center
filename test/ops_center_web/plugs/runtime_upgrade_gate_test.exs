defmodule OpsCenterWeb.Plugs.RuntimeUpgradeGateTest do
  @moduledoc """
  B-1449 (SDK-01a): /runtime-upgrade is gated off by default and never accepts a
  tenant-held credential.
  """
  use OpsCenterWeb.ConnCase, async: false

  alias OpsCenter.ControlPlane.EnvBuilder
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory

  setup do
    prev_enabled = Application.get_env(:ops_center, :runtime_upgrade_enabled)
    prev_runtime_enabled = Application.get_env(:ops_center, :runtime_upgrade_enabled)
    prev_auth = Application.get_env(:ops_center_runtime, :auth_token)

    on_exit(fn ->
      if is_nil(prev_enabled) do
        Application.delete_env(:ops_center, :runtime_upgrade_enabled)
      else
        Application.put_env(:ops_center, :runtime_upgrade_enabled, prev_enabled)
      end

      if is_nil(prev_runtime_enabled) do
        Application.delete_env(:ops_center, :runtime_upgrade_enabled)
      else
        Application.put_env(:ops_center, :runtime_upgrade_enabled, prev_runtime_enabled)
      end

      if is_nil(prev_auth) do
        Application.delete_env(:ops_center_runtime, :auth_token)
      else
        Application.put_env(:ops_center_runtime, :auth_token, prev_auth)
      end
    end)

    :ok
  end

  describe "the route gate" do
    test "404s every credential while disabled (the default)" do
      Application.delete_env(:ops_center, :runtime_upgrade_enabled)

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer any-credential-at-all")
        |> post("/runtime-upgrade/apply", %{"tarball_path" => "/tmp/x.tar"})

      assert conn.status == 404
    end

    test "enabled via the new :runtime_upgrade_enabled key alone (B-4731 Phase A)" do
      Application.delete_env(:ops_center, :runtime_upgrade_enabled)
      Application.put_env(:ops_center, :runtime_upgrade_enabled, true)
      Application.put_env(:ops_center_runtime, :auth_token, "control-plane-token")

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer tenant-held-value")
        |> post("/runtime-upgrade/apply", %{"tarball_path" => "/tmp/x.tar"})

      # Enabled = the route admits to existing (401 from the lib's own auth),
      # not the gate's 404.
      assert conn.status == 401
    end

    test "an ordinary tenant credential is rejected while enabled" do
      Application.put_env(:ops_center, :runtime_upgrade_enabled, true)
      # The control plane's own token — a tenant holding a DIFFERENT (or the
      # historical shared) value must not pass.
      Application.put_env(:ops_center_runtime, :auth_token, "control-plane-token")

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer tenant-held-value")
        |> post("/runtime-upgrade/apply", %{"tarball_path" => "/tmp/x.tar"})

      assert conn.status == 401
    end
  end

  describe "UPGRADE_AUTH_TOKEN emission (B-1449 step 3)" do
    defp bind_upgrade_token!(slug) do
      :ok =
        Secret.set_secret(
          "system",
          "upgrade_auth_token",
          "shared-upgrade-token",
          "review probe",
          authorize?: false
        )

      {:ok, _} =
        ContainerBinding.create_binding(
          %{
            project_slug: slug,
            env_var_name: "UPGRADE_AUTH_TOKEN",
            secret_service: "system",
            secret_key: "upgrade_auth_token"
          },
          authorize?: false
        )

      :ok
    end

    test "the env file omits UPGRADE_AUTH_TOKEN unless the project opts in" do
      slug = "upg-#{System.unique_integer([:positive])}"
      project = Factory.create!(:project, %{slug: slug, database_name: "none", port: 4000})
      bind_upgrade_token!(slug)

      env = EnvBuilder.build_map(project, "server1")
      bundle = EnvBuilder.bundle_secrets_map(project, "server1")

      refute Map.has_key?(env, "UPGRADE_AUTH_TOKEN")
      refute Map.has_key?(bundle, "UPGRADE_AUTH_TOKEN")
    end

    test "a project with OPS_CENTER_RUNTIME=enabled keeps its binding (B-4731 Phase A)" do
      slug = "upg-#{System.unique_integer([:positive])}"

      project =
        Factory.create!(:project, %{
          slug: slug,
          database_name: "none",
          port: 4000,
          config: %{"OPS_CENTER_RUNTIME" => "enabled"}
        })

      bind_upgrade_token!(slug)

      assert EnvBuilder.build_map(project, "server1")["UPGRADE_AUTH_TOKEN"] ==
               "shared-upgrade-token"
    end
  end
end

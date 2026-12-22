defmodule OpsCenter.ControlPlane.BundleMigrationTest do
  @moduledoc """
  B-11: the bundle migration (run by `bin/migrate` on every release start)
  flips a project's sensitive env-file bindings to the sealed bundle, but
  leaves the control plane's own alone: `ops_center` issues bundles and
  fetches none.
  """
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureIO

  alias OpsCenter.ControlPlane.BundleMigration
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Factory

  defp b(attrs) do
    Map.merge(
      %{project_slug: "app", env_var_name: "API_SECRET", via: :env_file, is_active: true},
      attrs
    )
  end

  describe "candidate?/1" do
    test "a project's sensitive env-file binding is a candidate" do
      assert BundleMigration.candidate?(b(%{}))
      assert BundleMigration.candidate?(b(%{env_var_name: "DB_PASSWORD"}))
    end

    test "the control plane's bindings are never candidates" do
      refute BundleMigration.candidate?(b(%{project_slug: "ops_center"}))

      refute BundleMigration.candidate?(b(%{project_slug: "ops_center", env_var_name: "CLOAK_KEYS"}))
    end

    test "boot-critical, inactive, already bundled and plain names are not" do
      refute BundleMigration.candidate?(b(%{env_var_name: "HEARTBEAT_TOKEN"}))
      refute BundleMigration.candidate?(b(%{env_var_name: "OPS_CENTER_URL"}))
      refute BundleMigration.candidate?(b(%{is_active: false}))
      refute BundleMigration.candidate?(b(%{via: :bundle}))
      refute BundleMigration.candidate?(b(%{env_var_name: "LOG_LEVEL"}))
    end

    test "candidates/1 keeps only candidates" do
      keep = b(%{})
      assert BundleMigration.candidates([keep, b(%{project_slug: "ops_center"})]) == [keep]
    end
  end

  describe "Release.migrate_bindings_to_bundle/0" do
    test "flips a project's binding, leaves the control plane's, logs no error" do
      app = Factory.create!(:project, %{})

      cp =
        Factory.create!(:project, %{
          slug: "ops_center",
          name: "OpsCenter",
          database_name: "ops_center"
        })

      for slug <- [app.slug, cp.slug] do
        {:ok, _} =
          ContainerBinding.create_binding(
            %{
              project_slug: slug,
              env_var_name: "GITHUB_WEBHOOK_SECRET",
              secret_service: slug,
              secret_key: "github_webhook_secret",
              via: :env_file
            },
            authorize?: false
          )
      end

      out = capture_io(fn -> OpsCenter.Release.migrate_bindings_to_bundle() end)

      refute out =~ "ERR"
      assert out =~ "1 binding(s) to flip"

      assert via(app.slug) == :bundle
      assert via("ops_center") == :env_file
    end
  end

  defp via(slug) do
    {:ok, bindings} = Ash.read(ContainerBinding, authorize?: false)

    Enum.find(bindings, &(&1.project_slug == slug and &1.env_var_name == "GITHUB_WEBHOOK_SECRET")).via
  end
end

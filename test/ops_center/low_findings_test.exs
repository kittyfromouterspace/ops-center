defmodule OpsCenter.LowFindingsTest do
  @moduledoc "B-4852: low-severity control-plane fixes from the OSS release review."
  use OpsCenter.DataCase, async: false

  alias Mix.Tasks.OpsCenter.ControlPlane.PruneOrphanedIntents
  alias Mix.Tasks.Opscenter.MigrateBindingsToBundle
  alias OpsCenter.Domain.OperatorAction
  alias OpsCenter.Domain.Project
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.SshProvisioner

  describe "project identifiers are shell/SQL safe" do
    test "a slug or database_name with shell or SQL metacharacters is refused" do
      for bad <- ["a;rm -rf /", "x'y", "Upper", "a b", "$(id)", ""] do
        assert {:error, _} =
                 Project.create(Factory.build(:project, %{slug: bad}), authorize?: false),
               "slug #{inspect(bad)} accepted"
      end

      assert {:error, _} =
               Project.create(Factory.build(:project, %{database_name: "db; DROP"}),
                 authorize?: false
               )
    end

    test "ordinary slugs pass" do
      for ok <- ["app_a", "tenant-a-12", "blog"] do
        assert {:ok, _} = Project.create(Factory.build(:project, %{slug: ok}), authorize?: false)
      end
    end

    test "the provisioner refuses unsafe identifiers before building a script" do
      assert SshProvisioner.safe_identifier?("app_a")
      refute SshProvisioner.safe_identifier?("x'; DROP ROLE postgres; --")
      refute SshProvisioner.safe_identifier?("tenant-a")
    end
  end

  describe "OperatorAction is an append-only audit" do
    test "has no destroy action and a non-admin cannot write it" do
      refute Ash.Resource.Info.action(OperatorAction, :destroy)
      user = Factory.create!(:user)

      refute Ash.can?({OperatorAction, :record}, user)
      refute Ash.can?({OperatorAction, :update_outcome}, user, maybe_is: false)
      assert Ash.can?({OperatorAction, :record}, Factory.create!(:admin))
    end
  end

  describe "mix tasks default to a dry run" do
    test "migrate_bindings_to_bundle writes only with --apply" do
      assert MigrateBindingsToBundle.dry_run?([])
      assert MigrateBindingsToBundle.dry_run?(["--dryrun"])
      refute MigrateBindingsToBundle.dry_run?(["--apply"])
    end

    test "prune_orphaned_intents writes only with --apply" do
      assert PruneOrphanedIntents.dry_run?([])
      refute PruneOrphanedIntents.dry_run?(["--apply"])

      assert PruneOrphanedIntents.dry_run?([
               "--apply",
               "--dry-run"
             ])
    end
  end

  describe "CORS" do
    test "prod allows no browser origin unless MOBILE_CORS_ORIGINS is set" do
      runtime = File.read!(Path.expand("../../config/runtime.exs", __DIR__))
      assert runtime =~ ~r/if config_env\(\) == :prod do\s+config :cors_plug, origin: \[\]/
    end
  end
end

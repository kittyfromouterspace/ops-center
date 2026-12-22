defmodule Mix.Tasks.Opscenter.MigrateBindingsToBundle do
  @shortdoc "B-024: migrate sensitive ContainerBindings to via: :bundle"
  @moduledoc """
  B-024: Flip sensitive ContainerBinding rows from via: :env_file to via: :bundle.

  Sensitive env vars should be delivered via the sealed VmBootToken bundle
  (OpsCenter.Runtime fetches at boot, stores in :persistent_term + System.put_env)
  rather than written to /etc/firecracker/<slug>.env on the host disk.

  ## Usage

      mix opscenter.migrate_bindings_to_bundle [--apply]

  By default prints what would change without writing. Only `--apply`
  writes (B-4852: any other argument used to write).

  ## What gets flipped

  See `OpsCenter.ControlPlane.BundleMigration`: active `:env_file` bindings
  with a sensitive name. Boot-critical keys (OPS_CENTER_URL, RELEASE_COOKIE,
  etc.) and the control plane's own bindings are never flipped.

  ## After running

  Once flipped, the on-disk env file will no longer contain sensitive values.
  Run `mix opscenter.sync_all_intents` or trigger a reconciler pass so all
  running VMs get a fresh bundle with the new layout.
  """

  use Mix.Task

  @doc false
  def dry_run?(args), do: "--apply" not in args

  @impl Mix.Task
  def run(args) do
    dry_run = dry_run?(args)

    Mix.Task.run("app.start")

    candidates = find_candidates()

    if candidates == [] do
      Mix.shell().info("No sensitive :env_file bindings found — nothing to do.")
    else
      Mix.shell().info("Found #{length(candidates)} binding(s) to flip to :bundle:")

      Enum.each(candidates, fn b ->
        Mix.shell().info("  [#{b.project_slug}] #{b.env_var_name}")
      end)

      if dry_run do
        Mix.shell().info("\nDry run — pass --apply to write changes.")
      else
        Enum.each(candidates, &flip_to_bundle/1)
        Mix.shell().info("\nDone. #{length(candidates)} binding(s) updated.")

        Mix.shell().info("Trigger a reconciler pass or run mix opscenter.sync_all_intents to push new bundles.")
      end
    end
  end

  # B-11: the same rule as every bin/migrate (OpsCenter.ControlPlane.BundleMigration);
  # the control plane's own bindings are never candidates.
  defp find_candidates do
    {:ok, all} = Ash.read(OpsCenter.Domain.ContainerBinding, authorize?: false)
    OpsCenter.ControlPlane.BundleMigration.candidates(all)
  end

  defp flip_to_bundle(binding) do
    binding
    |> Ash.Changeset.for_update(:update, %{via: :bundle}, authorize?: false)
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, _} ->
        Mix.shell().info("  ✓ [#{binding.project_slug}] #{binding.env_var_name}")

      {:error, reason} ->
        Mix.shell().error("  ✗ [#{binding.project_slug}] #{binding.env_var_name}: #{inspect(reason)}")
    end
  end
end

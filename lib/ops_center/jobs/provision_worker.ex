defmodule OpsCenter.Jobs.ProvisionWorker do
  @moduledoc """
  Oban worker that provisions server-side infrastructure for a mission.
  Creates database, PgBouncer entry, env file, and allocates a VM IP.
  Generates and stores all required secrets via the ContainerBinding system.
  Streams output via PubSub for live viewing.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Domain.Project
  alias OpsCenter.Infrastructure.DatabaseProvisioner
  alias OpsCenter.Infrastructure.GitHubProvisioner
  alias OpsCenter.Infrastructure.ProvisioningGate
  alias OpsCenter.Infrastructure.SshProvisioner
  alias OpsCenter.PubSub.Broadcaster

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => project_id}}) do
    # B-1448 (SEC-09/SEC-10): the Oban job is insertable by anyone who can
    # reach the LiveView event, so the worker enforces the break-glass gate
    # independently of the UI.
    if ProvisioningGate.active?() do
      Logger.info("ProvisionWorker starting for project #{project_id}")

      case Ash.get(Project, project_id, authorize?: false) do
        {:ok, project} ->
          provision_project(project)

        {:error, _} ->
          {:error, "Project #{project_id} not found"}
      end
    else
      ProvisioningGate.refuse!("provision_worker",
        project_id: project_id,
        reason: "no_break_glass_window"
      )

      {:error, :provisioning_break_glass_closed}
    end
  end

  defp provision_project(project) do
    db_password = generate_secret()
    secret_key_base = generate_secret()
    token_signing_secret = generate_secret()
    cloak_key = generate_cloak_key()
    release_cookie = generate_release_cookie()
    network_id = allocate_network_id()

    store_project_secrets(project.slug, %{
      db_password: db_password,
      secret_key_base: secret_key_base,
      token_signing_secret: token_signing_secret,
      cloak_key: cloak_key,
      release_cookie: release_cookie
    })

    # B-4732: MariaDB/Redis provisioning for non-PostgreSQL stacks.
    # Non-fatal by design — hosts may be unconfigured on a fresh install;
    # the provisioner is idempotent and re-runnable.
    provision_databases(project)

    Broadcaster.broadcast(:provisioning, project.id, %{
      event: :started,
      project_id: project.id
    })

    case SshProvisioner.provision(project, db_password, secret_key_base,
           project_id: project.id,
           network_id: network_id,
           release_cookie: release_cookie
         ) do
      {:ok, vm_ip} ->
        Ash.update(
          project,
          %{
            provisioned: true,
            provisioned_at: DateTime.utc_now(),
            vm_ip: vm_ip,
            network_id: network_id,
            release_cookie: release_cookie
          },
          action: :update,
          authorize?: false
        )

        # GitHub provisioning (non-fatal — can be retried from project page)
        provision_github(project)

        Broadcaster.broadcast(:provisioning, project.id, %{
          event: :completed,
          project_id: project.id
        })

        Logger.info("ProvisionWorker completed for #{project.slug} (VM IP: #{vm_ip})")
        :ok

      {:error, {exit_code, output}} when is_integer(exit_code) ->
        error_msg = "Provisioning failed with exit code #{exit_code}"
        Logger.error("ProvisionWorker failed for #{project.slug}: #{error_msg}\n#{output}")

        Broadcaster.broadcast(:provisioning, project.id, %{
          event: :failed,
          project_id: project.id,
          error: error_msg
        })

        {:error, error_msg}

      {:error, reason} ->
        error_msg = "Provisioning error: #{inspect(reason)}"
        Logger.error("ProvisionWorker failed for #{project.slug}: #{error_msg}")

        Broadcaster.broadcast(:provisioning, project.id, %{
          event: :failed,
          project_id: project.id,
          error: error_msg
        })

        {:error, error_msg}
    end
  end

  defp provision_databases(project) do
    if OpsCenter.ControlPlane.EnvBuilder.db_engine_of(project) == :mariadb do
      case DatabaseProvisioner.provision(project) do
        {:ok, _} ->
          Logger.info("ProvisionWorker: MariaDB/Redis provisioned for #{project.slug}")

        {:error, reason} ->
          Logger.warning("ProvisionWorker: database provisioning deferred for #{project.slug}: #{inspect(reason)}")
      end
    end

    :ok
  end

  defp store_project_secrets(project_slug, secrets) do
    # Store all secrets in the vault
    secret_defs = [
      {"db_password", secrets.db_password, "Database password"},
      {"secret_key_base", secrets.secret_key_base, "Phoenix secret key base"},
      {"token_signing_secret", secrets.token_signing_secret, "Token signing secret"},
      {"cloak_key", secrets.cloak_key, "Cloak encryption key"},
      {"release_cookie", secrets.release_cookie, "Erlang distribution cookie"}
    ]

    for {key, value, description} <- secret_defs do
      Ash.create(
        OpsCenter.Domain.Secret,
        %{
          service: project_slug,
          key: key,
          encrypted_value: value,
          description: "#{description} for #{project_slug}",
          is_active: true
        },
        action: :create,
        authorize?: false
      )
    end

    # Create container bindings that map secrets to env vars
    binding_defs = [
      {"DB_PASSWORD", "db_password", "Database password"},
      {"SECRET_KEY_BASE", "secret_key_base", "Phoenix secret key base"},
      {"TOKEN_SIGNING_SECRET", "token_signing_secret", "Token signing secret"},
      {"CLOAK_KEY", "cloak_key", "Cloak encryption key"},
      {"RELEASE_COOKIE", "release_cookie", "Erlang distribution cookie"}
    ]

    for {env_var, secret_key, description} <- binding_defs do
      Ash.create(
        OpsCenter.Domain.ContainerBinding,
        %{
          project_slug: project_slug,
          env_var_name: env_var,
          secret_service: project_slug,
          secret_key: secret_key,
          description: description,
          is_active: true
        },
        action: :create,
        authorize?: false
      )
    end

    :ok
  end

  defp generate_secret do
    32 |> :crypto.strong_rand_bytes() |> Base.encode64(padding: false)
  end

  defp generate_cloak_key do
    # Cloak expects a 32-byte key, base64-encoded
    32 |> :crypto.strong_rand_bytes() |> Base.encode64()
  end

  defp generate_release_cookie do
    # 64-char alphanumeric cookie for Erlang distribution
    48 |> :crypto.strong_rand_bytes() |> Base.encode64(padding: false) |> binary_part(0, 64)
  end

  defp allocate_network_id do
    used_ids =
      Project
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.network_id)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    Enum.find(1..255, fn id -> id not in used_ids end)
  end

  defp provision_github(project) do
    if GitHubProvisioner.github_connected?() do
      case GitHubProvisioner.provision(project) do
        {:ok, _} ->
          Broadcaster.broadcast(:provisioning, project.id, %{
            event: :log_output,
            project_id: project.id,
            data: "==> GitHub deploy key and webhook configured\n"
          })

        {:error, reason} ->
          Logger.warning("GitHub provisioning failed for #{project.slug}: #{inspect(reason)}")

          Broadcaster.broadcast(:provisioning, project.id, %{
            event: :log_output,
            project_id: project.id,
            data: "WARNING: GitHub setup failed (can retry from project page): #{inspect(reason)}\n"
          })
      end
    else
      Logger.info("GitHub not connected, skipping GitHub provisioning for #{project.slug}")
    end
  end
end

defmodule OpsCenter.Jobs.ProvisionWorker do
  @moduledoc """
  Oban worker that provisions server-side infrastructure for a mission.
  Creates database, PgBouncer entry, env file, and allocates a VM IP.
  Generates and stores all required secrets via the ContainerBinding system.
  Streams output via PubSub for live viewing.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Infrastructure.AnsibleDatabases
  alias OpsCenter.Infrastructure.DatabaseProvisioner
  alias OpsCenter.Infrastructure.GitHubProvisioner
  alias OpsCenter.Infrastructure.ProvisioningGate
  alias OpsCenter.Infrastructure.SshProvisioner
  alias OpsCenter.PubSub.Broadcaster

  require Ash.Query
  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => project_id} = args}) do
    # B-1448 (SEC-09/SEC-10): the Oban job is insertable by anyone who can
    # reach the LiveView event, so the worker enforces the break-glass gate
    # independently of the UI.
    if ProvisioningGate.active?() do
      Logger.info("ProvisionWorker starting for project #{project_id}")

      case Ash.get(Project, project_id, authorize?: false) do
        {:ok, project} ->
          project
          |> provision_project(Map.get(args, "pg_extensions", []))
          |> record_outcome(project)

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

  # B-1: keep the failure reason on the project; the step log is only
  # broadcast, so otherwise nothing could explain a failure afterwards.
  # Success paths clear it in their own update.
  defp record_outcome({:error, reason} = error, project) do
    message = if is_binary(reason), do: reason, else: inspect(reason)

    case Ash.update(project, %{provisioning_error: message}, action: :update, authorize?: false) do
      {:ok, _} ->
        :ok

      {:error, e} ->
        Logger.warning("ProvisionWorker: could not record the failure for #{project.slug}: #{inspect(e)}")
    end

    error
  end

  defp record_outcome(result, _project), do: result

  defp provision_project(project, pg_extensions) do
    case AnsibleDatabases.mode() do
      :ansible -> provision_ansible(project, pg_extensions)
      :ssh -> provision_ssh(project, pg_extensions)
    end
  end

  # B-1: the installation declares its databases in Ansible. Check that the
  # database is there (repeated here because the UI queues this job without
  # FleetControl's pre-check), create the app secrets except the database
  # password, and run no host step.
  defp provision_ansible(project, pg_extensions) do
    Broadcaster.broadcast(:provisioning, project.id, %{event: :started, project_id: project.id})

    with :ok <- ansible_check(project, pg_extensions),
         {:ok, secrets} <-
           ensure_project_secrets(project.slug,
             generate_db_password: not AnsibleDatabases.postgres?(project)
           ),
         {:ok, vm_ip} <- existing_or_new_vm_ip(project) do
      provision_databases(project)

      case Ash.update(
             project,
             %{
               provisioned: true,
               provisioned_at: DateTime.utc_now(),
               vm_ip: vm_ip,
               network_id: ansible_network_id(project),
               release_cookie: secrets.release_cookie,
               provisioning_error: nil
             },
             action: :update,
             authorize?: false
           ) do
        {:ok, _} ->
          provision_github(project)

          Broadcaster.broadcast(:provisioning, project.id, %{
            event: :completed,
            project_id: project.id
          })

          Logger.info("ProvisionWorker completed for #{project.slug} (Ansible-declared database, VM IP #{vm_ip})")

          log_overlay_instructions(project)

          :ok

        {:error, e} ->
          fail(project, "Provisioning error: #{inspect(e)}")
      end
    else
      {:error, reason} when is_binary(reason) -> fail(project, reason)
      {:error, reason} -> fail(project, "Provisioning error: #{inspect(reason)}")
    end
  end

  # B-5167: in Ansible mode no host step creates the project's VXLAN bridge;
  # the installation declares it. A project that does not use the overlay
  # (Project.cluster_overlay?/1) gets no network_id, and loses one an earlier
  # run gave it, so its VMs start without a cluster NIC. One that uses it
  # keeps its network_id or gets the next free one.
  defp ansible_network_id(project) do
    cond do
      not Project.cluster_overlay?(project) -> nil
      is_integer(project.network_id) -> project.network_id
      true -> allocate_network_id()
    end
  end

  defp log_overlay_instructions(project) do
    project =
      Project |> Ash.Query.filter(id == ^project.id) |> Ash.read_one!(authorize?: false)

    case Project.cluster_bridge(project) do
      nil ->
        :ok

      bridge ->
        Logger.warning(
          "ProvisionWorker: #{project.slug} uses cluster overlay #{bridge} (network_id #{project.network_id}). " <>
            "In Ansible mode the installation creates it: declare projects.#{project.slug}.network_id " <>
            "and cluster_bridge_name in group_vars, add #{bridge} with each host's 10.10.#{project.network_id}.<n> " <>
            "address to that host's fusebox_cluster_bridges, and run playbooks/setup-cluster-networks.yml. " <>
            "Until then its VMs cannot start."
        )
    end
  end

  @doc false
  # Shared with FleetControl's pre-check: `:ok`, or the instructions.
  def ansible_check(project, pg_extensions) do
    if AnsibleDatabases.postgres?(project) do
      case AnsibleDatabases.check(project) do
        :ok ->
          :ok

        {:error, missing} ->
          {:error, AnsibleDatabases.instructions(project, missing, pg_extensions)}
      end
    else
      :ok
    end
  end

  defp existing_or_new_vm_ip(%{vm_ip: ip}) when is_binary(ip) and ip != "", do: {:ok, ip}
  defp existing_or_new_vm_ip(_project), do: SshProvisioner.allocate_vm_ip()

  defp fail(project, error_msg) do
    Logger.error("ProvisionWorker failed for #{project.slug}: #{error_msg}")

    Broadcaster.broadcast(:provisioning, project.id, %{
      event: :failed,
      project_id: project.id,
      error: error_msg
    })

    {:error, error_msg}
  end

  defp provision_ssh(project, pg_extensions) do
    # B-5108 (repairs B-1448 SEC-09): secrets are encrypted, a re-run reuses
    # them, and a failed write stops here, before anything touches a host.
    case ensure_project_secrets(project.slug) do
      {:ok, secrets} ->
        provision_project(project, secrets, pg_extensions)

      {:error, reason} ->
        error_msg = "Provisioning error: secrets: #{inspect(reason)}"
        Logger.error("ProvisionWorker failed for #{project.slug}: #{error_msg}")

        Broadcaster.broadcast(:provisioning, project.id, %{
          event: :failed,
          project_id: project.id,
          error: error_msg
        })

        {:error, error_msg}
    end
  end

  defp provision_project(project, secrets, pg_extensions) do
    %{db_password: db_password, secret_key_base: secret_key_base, release_cookie: release_cookie} =
      secrets

    network_id = allocate_network_id()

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
           release_cookie: release_cookie,
           pg_extensions: pg_extensions
         ) do
      {:ok, vm_ip} ->
        Ash.update(
          project,
          %{
            provisioned: true,
            provisioned_at: DateTime.utc_now(),
            vm_ip: vm_ip,
            network_id: network_id,
            release_cookie: release_cookie,
            provisioning_error: nil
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
    if DatabaseProvisioner.needed?(project) do
      case DatabaseProvisioner.provision(project) do
        {:ok, _} ->
          Logger.info("ProvisionWorker: MariaDB/Redis provisioned for #{project.slug}")

        {:error, reason} ->
          Logger.warning("ProvisionWorker: database provisioning deferred for #{project.slug}: #{inspect(reason)}")
      end
    end

    :ok
  end

  @secret_defs [
    {:db_password, "DB_PASSWORD", "Database password", :generate_secret},
    {:secret_key_base, "SECRET_KEY_BASE", "Phoenix secret key base", :generate_secret_key_base},
    {:token_signing_secret, "TOKEN_SIGNING_SECRET", "Token signing secret", :generate_secret},
    {:cloak_key, "CLOAK_KEY", "Cloak encryption key", :generate_cloak_key},
    {:release_cookie, "RELEASE_COOKIE", "Erlang distribution cookie", :generate_release_cookie}
  ]

  @doc """
  Makes sure the project's app secrets exist, encrypted, with the bindings
  that map them to env vars. Existing secrets are reused, so a re-run does not
  rotate them. Returns the plaintext values for provisioning, or the first
  error.
  """
  @spec ensure_project_secrets(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def ensure_project_secrets(project_slug, opts \\ []) do
    # B-1: with an Ansible-declared database the password is the vault's,
    # set by a person; generating one here could never match it.
    generate_db_password? = Keyword.get(opts, :generate_db_password, true)

    Enum.reduce_while(@secret_defs, {:ok, %{}}, fn {name, env_var, description, generator}, {:ok, acc} ->
      key = Atom.to_string(name)

      generator =
        if name == :db_password and not generate_db_password?, do: :must_exist, else: generator

      with {:ok, value} <- ensure_secret(project_slug, key, description, generator),
           :ok <- ensure_binding(project_slug, env_var, key, description) do
        {:cont, {:ok, Map.put(acc, name, value)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp ensure_secret(project_slug, key, description, generator) do
    case Secret.get_by_service_and_key(project_slug, key,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, nil} when generator == :must_exist ->
        {:error, "the secret #{project_slug}/#{key} is not set: set it in the ops-center UI first"}

      {:ok, nil} ->
        value = apply_generator(generator)

        case Secret.set_secret(project_slug, key, value, "#{description} for #{project_slug}", authorize?: false) do
          :ok -> {:ok, value}
          {:ok, _} -> {:ok, value}
          {:error, reason} -> {:error, {:secret_write_failed, key, reason}}
        end

      {:ok, existing} ->
        case OpsCenter.Vault.decrypt(existing.encrypted_value) do
          {:ok, value} when is_binary(value) ->
            if too_short?(generator, value),
              do: replace_short_secret(project_slug, key, description, generator),
              else: {:ok, value}

          _ ->
            {:error, {:undecryptable_secret, key}}
        end

      {:error, reason} ->
        {:error, {:secret_read_failed, key, reason}}
    end
  end

  defp ensure_binding(project_slug, env_var, key, description) do
    existing =
      ContainerBinding
      |> Ash.Query.filter(project_slug == ^project_slug and env_var_name == ^env_var)
      |> Ash.read_one(authorize?: false)

    case existing do
      {:ok, nil} ->
        %{
          project_slug: project_slug,
          env_var_name: env_var,
          secret_service: project_slug,
          secret_key: key,
          description: description,
          is_active: true
        }
        |> ContainerBinding.create_binding(authorize?: false)
        |> case do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, {:binding_write_failed, env_var, reason}}
        end

      {:ok, _binding} ->
        :ok

      {:error, reason} ->
        {:error, {:binding_read_failed, env_var, reason}}
    end
  end

  # B-15: Phoenix's cookie session store refuses a secret_key_base under 64
  # bytes and raises on every response that writes the session. Keys generated
  # before the fix were 43 characters. Replacing one only invalidates sessions
  # it could never have issued.
  @min_secret_key_base 64

  defp too_short?(:generate_secret_key_base, value), do: byte_size(value) < @min_secret_key_base
  defp too_short?(_generator, _value), do: false

  defp replace_short_secret(project_slug, key, description, generator) do
    value = apply_generator(generator)

    Logger.warning(
      "ProvisionWorker: #{project_slug}/#{key} was shorter than #{@min_secret_key_base} bytes; replaced it (B-15)"
    )

    case Secret.set_secret(project_slug, key, value, "#{description} for #{project_slug}", authorize?: false) do
      :ok -> {:ok, value}
      {:ok, _} -> {:ok, value}
      {:error, reason} -> {:error, {:secret_write_failed, key, reason}}
    end
  end

  defp apply_generator(:generate_secret), do: generate_secret()
  defp apply_generator(:generate_secret_key_base), do: generate_secret_key_base()
  defp apply_generator(:generate_cloak_key), do: generate_cloak_key()
  defp apply_generator(:generate_release_cookie), do: generate_release_cookie()

  defp generate_secret do
    32 |> :crypto.strong_rand_bytes() |> Base.encode64(padding: false)
  end

  # 64 random bytes, 86 characters: above Phoenix's 64-byte minimum.
  defp generate_secret_key_base do
    64 |> :crypto.strong_rand_bytes() |> Base.encode64(padding: false)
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

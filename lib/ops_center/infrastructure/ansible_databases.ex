defmodule OpsCenter.Infrastructure.AnsibleDatabases do
  @moduledoc """
  B-1: provisioning on installations that declare their databases in Ansible.

  An installation built with this repo's playbooks declares Postgres roles,
  databases and extensions in `group_vars/postgres.yml` and creates them with
  `create-databases.yml`; PgBouncer's database list is rebuilt from that
  declaration. The old SSH provisioner cannot work there (root SSH is off,
  and a PgBouncer entry it adds is reverted). So in `ansible` mode,
  provisioning only checks that the database is there, and otherwise refuses
  with exactly what to add.

  Mode: `config :ops_center, :database_provisioning` (`DATABASE_PROVISIONING`),
  `:ansible` by default, `:ssh` for a legacy single host.

  The database password lives in the Ansible vault. ops center holds the
  same value as the secret `<slug>/db_password`, set by a person in the UI;
  in this mode it is never generated, because a generated one could never
  match the vault.
  """

  alias OpsCenter.Domain.Secret

  # Stacks whose app connects to Postgres (DatabaseRequiredForStack: the
  # MariaDB stacks are provisioned by DatabaseProvisioner).
  @postgres_stacks [:phoenix, :otp]

  @type missing :: :role | :database | {:database_owner, String.t()} | :db_password

  @spec mode() :: :ansible | :ssh
  def mode do
    case Application.get_env(:ops_center, :database_provisioning) do
      mode when mode in [:ssh, "ssh"] -> :ssh
      _ -> :ansible
    end
  end

  @doc "Whether this project needs a Postgres database at all."
  @spec postgres?(map()) :: boolean()
  def postgres?(project), do: (project.stack || :phoenix) in @postgres_stacks and is_binary(project.database_name)

  @doc """
  `:ok` when the role `<slug>`, the database owned by it, and the
  `db_password` secret all exist; otherwise the missing pieces.
  """
  @spec check(map()) :: :ok | {:error, [missing()]}
  def check(project) do
    catalog =
      Application.get_env(
        :ops_center,
        :database_catalog,
        OpsCenter.Infrastructure.DatabaseCatalog
      )

    missing =
      Enum.reject(
        [
          if(!catalog.role_exists?(project.slug), do: :role),
          case catalog.database_owner(project.database_name) do
            nil -> :database
            owner when owner == project.slug -> nil
            owner -> {:database_owner, owner}
          end,
          if(!db_password?(project.slug), do: :db_password)
        ],
        &is_nil/1
      )

    if missing == [], do: :ok, else: {:error, missing}
  end

  defp db_password?(slug) do
    match?(
      {:ok, %{}},
      Secret.get_by_service_and_key(slug, "db_password",
        authorize?: false,
        not_found_error?: false
      )
    )
  end

  @doc """
  What to do, for a refusal. Names only, never a secret value.
  """
  @spec instructions(map(), [missing()], [String.t()]) :: String.t()
  def instructions(project, missing, extensions \\ []) do
    slug = project.slug
    db = project.database_name

    ext_lines =
      Enum.map_join(extensions, "", fn ext -> "\n    - db: #{db}\n      name: #{ext}" end)

    """
    #{slug}: this installation declares its databases in Ansible, and the database is not ready (missing: #{Enum.map_join(missing, ", ", &describe/1)}). Nothing was generated or changed.

    1. Add to group_vars/postgres.yml in your inventory:
      postgresql_databases:
        - name: #{db}
          owner: #{slug}
      postgresql_users:
        - name: #{slug}
          password: "{{ vault_postgres_#{slug}_password }}"#{if ext_lines == "", do: "", else: "\n  postgresql_extensions:" <> ext_lines}
    2. Put a new password into the vault as vault_postgres_#{slug}_password.
    3. Run playbooks/create-databases.yml. It also adds the database to PgBouncer.
    4. In the ops-center UI, set the secret #{slug}/db_password to the same password. Never paste it into a chat or a tool.
    5. Run provision_project again.
    """
  end

  defp describe(:role), do: "role"
  defp describe(:database), do: "database"
  defp describe({:database_owner, owner}), do: "database is owned by #{owner}"
  defp describe(:db_password), do: "secret db_password"
end

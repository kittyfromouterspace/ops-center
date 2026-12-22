defmodule OpsCenter.Jobs.ProvisionAnsibleModeTest do
  @moduledoc """
  B-1: on an installation that declares its databases in Ansible,
  provisioning checks the database instead of creating it over root SSH,
  refuses with instructions before generating anything, never generates the
  database password, and keeps the failure reason on the project.
  """
  use OpsCenter.DataCase, async: false
  use Oban.Testing, repo: OpsCenter.Repo

  alias OpsCenter.Domain.FleetControl
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Factory
  alias OpsCenter.Infrastructure.AnsibleDatabases
  alias OpsCenter.Jobs.ProvisionWorker
  alias OpsCenter.Test.StubDatabaseCatalog

  require Ash.Query

  @slug "addon_app"

  setup do
    for {key, value} <- [
          database_provisioning: nil,
          database_catalog: StubDatabaseCatalog,
          provisioning_break_glass_until: DateTime.shift(DateTime.utc_now(), hour: 1)
        ] do
      previous = Application.get_env(:ops_center, key)
      on_exit(fn -> restore(key, previous) end)
      restore(key, value)
    end

    project =
      Factory.create!(:project, %{slug: @slug, database_name: @slug, stack: :phoenix})

    {:ok, project: project, admin: Factory.create!(:admin)}
  end

  defp restore(key, nil), do: Application.delete_env(:ops_center, key)
  defp restore(key, value), do: Application.put_env(:ops_center, key, value)

  defp provision(admin),
    do:
      FleetControl
      |> Ash.ActionInput.for_action(:provision_project, %{project: @slug, pg_extensions: ["vector"]}, actor: admin)
      |> Ash.run_action()

  defp reload, do: Project |> Ash.Query.filter(slug == ^@slug) |> Ash.read_one!(authorize?: false)

  defp secrets, do: Secret |> Ash.Query.filter(service == ^@slug) |> Ash.read!(authorize?: false) |> Enum.map(& &1.key)

  defp set_db_password, do: Secret.set_secret(@slug, "db_password", "same-as-vault", "test", authorize?: false)

  describe "mode" do
    test "defaults to ansible; ssh is the opt-in legacy path" do
      assert AnsibleDatabases.mode() == :ansible
      Application.put_env(:ops_center, :database_provisioning, :ssh)
      assert AnsibleDatabases.mode() == :ssh
    end
  end

  describe "check/1" do
    test "names each missing piece", %{project: project} do
      StubDatabaseCatalog.put([], %{})
      assert {:error, missing} = AnsibleDatabases.check(project)
      assert :role in missing
      assert :database in missing
      assert :db_password in missing
    end

    test "a database owned by another role is not enough", %{project: project} do
      StubDatabaseCatalog.put([@slug], %{@slug => "someone_else"})
      set_db_password()
      assert {:error, [{:database_owner, "someone_else"}]} = AnsibleDatabases.check(project)
    end

    test "role, database and password present is ok", %{project: project} do
      StubDatabaseCatalog.put([@slug], %{@slug => @slug})
      set_db_password()
      assert :ok = AnsibleDatabases.check(project)
    end
  end

  describe "provision_project in ansible mode" do
    test "refuses with instructions, generates nothing, queues nothing, keeps the reason",
         %{admin: admin} do
      StubDatabaseCatalog.put([], %{})

      assert {:error, error} = provision(admin)
      msg = Exception.message(error)
      assert msg =~ "postgres.yml"
      assert msg =~ "create-databases.yml"
      assert msg =~ "vault_postgres_#{@slug}_password"
      assert msg =~ "db_password"
      assert msg =~ "vector"

      assert secrets() == []
      refute_enqueued(worker: ProvisionWorker)
      assert reload().provisioning_error =~ "postgres.yml"
      refute reload().provisioned
    end

    test "with everything present, queues the worker", %{admin: admin} do
      StubDatabaseCatalog.put([@slug], %{@slug => @slug})
      set_db_password()
      assert {:ok, _} = provision(admin)
      assert_enqueued(worker: ProvisionWorker)
    end
  end

  describe "the worker in ansible mode" do
    test "provisions without host steps and never generates the db password", %{project: project} do
      StubDatabaseCatalog.put([@slug], %{@slug => @slug})
      set_db_password()

      assert :ok = perform_job(ProvisionWorker, %{"project_id" => project.id})

      p = reload()
      assert p.provisioned
      assert p.vm_ip
      assert p.network_id
      assert p.provisioning_error == nil

      {:ok, row} = Secret.get_by_service_and_key(@slug, "db_password", authorize?: false)
      assert {:ok, "same-as-vault"} = OpsCenter.Vault.decrypt(row.encrypted_value)

      assert Enum.sort(secrets()) ==
               ~w(cloak_key db_password release_cookie secret_key_base token_signing_secret)
    end

    test "repeats the check (the UI queues the job directly) and keeps the reason",
         %{project: project} do
      StubDatabaseCatalog.put([@slug], %{})

      assert {:error, _} = perform_job(ProvisionWorker, %{"project_id" => project.id})
      assert reload().provisioning_error =~ "postgres.yml"
      refute reload().provisioned
      assert secrets() == []
    end

    test "a later success clears the reason", %{project: project} do
      StubDatabaseCatalog.put([], %{})
      {:error, _} = perform_job(ProvisionWorker, %{"project_id" => project.id})
      assert reload().provisioning_error

      StubDatabaseCatalog.put([@slug], %{@slug => @slug})
      set_db_password()
      assert :ok = perform_job(ProvisionWorker, %{"project_id" => project.id})
      assert reload().provisioning_error == nil
    end
  end

  describe "cluster overlay (B-5167)" do
    test "a stack that does not use the overlay gets no network_id, and loses one it had" do
      p =
        Factory.create!(:project, %{slug: "lamp_app", database_name: nil, stack: :static})

      {:ok, p} =
        p |> Ash.Changeset.for_update(:update, %{network_id: 7}) |> Ash.update(authorize?: false)

      assert p.network_id == 7

      StubDatabaseCatalog.put([], %{})
      assert :ok = perform_job(ProvisionWorker, %{"project_id" => p.id})

      p = Project |> Ash.Query.filter(slug == "lamp_app") |> Ash.read_one!(authorize?: false)
      assert p.provisioned
      assert p.network_id == nil
    end

    test "a BEAM project keeps the network_id it already has", %{project: project} do
      {:ok, _} =
        project
        |> Ash.Changeset.for_update(:update, %{network_id: 9})
        |> Ash.update(authorize?: false)

      StubDatabaseCatalog.put([@slug], %{@slug => @slug})
      set_db_password()
      assert :ok = perform_job(ProvisionWorker, %{"project_id" => project.id})
      assert reload().network_id == 9
    end
  end

  describe "a stack without Postgres" do
    test "needs no database check", %{admin: admin} do
      Factory.create!(:project, %{slug: "static_site", database_name: nil, stack: :static})
      StubDatabaseCatalog.put([], %{})

      assert {:ok, _} =
               FleetControl
               |> Ash.ActionInput.for_action(:provision_project, %{project: "static_site"}, actor: admin)
               |> Ash.run_action()
    end
  end
end

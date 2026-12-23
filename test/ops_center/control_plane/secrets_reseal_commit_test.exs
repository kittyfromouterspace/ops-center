defmodule OpsCenter.ControlPlane.SecretsResealCommitTest do
  # B-34: apply_config reseals the VM's delivery token and then restarts the
  # app in place, both inside the reconciler dispatch's transaction. The VM
  # re-fetches before that transaction commits, so the reseal must commit on
  # its own first (the B-16 helper), or the VM boots with the old bundle.
  #
  # async: false — a shared sandbox lets the reseal's own process use the
  # test's connection.
  use OpsCenter.DataCase, async: false

  import ExUnit.CaptureLog

  alias OpsCenter.ControlPlane.Secrets
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Domain.VmBootToken
  alias OpsCenter.Repo

  setup do
    previous = Application.get_env(:ops_center, :boot_token_own_transaction)
    level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Application.put_env(:ops_center, :boot_token_own_transaction, previous)
      Logger.configure(level: level)
    end)

    project =
      OpsCenter.Factory.create!(:project, %{
        slug: "rs-#{System.unique_integer([:positive])}",
        database_name: "none",
        port: 4001
      })

    {:ok, %{token: token}} =
      Secrets.issue_boot_token(project, "server1", "abc123", "#{project.slug}-abc123", ttl_seconds: 60)

    {:ok, bundle0} = Secrets.consume_token(token, "10.0.0.1")
    refute Map.has_key?(bundle0, "DEPLOY_KEY_FOO")

    :ok =
      Secret.set_secret(project.slug, "deploy_key_foo", "NEW-KEY", "deploy key", authorize?: false)

    {:ok, _} =
      ContainerBinding.create_binding(
        %{
          project_slug: project.slug,
          env_var_name: "DEPLOY_KEY_FOO",
          secret_service: project.slug,
          secret_key: "deploy_key_foo",
          via: :bundle
        },
        authorize?: false
      )

    {:ok, project: project, token: token}
  end

  # The sandbox has one connection, held by the test's open transaction, so
  # the reseal's own process cannot read from it here (in production it takes
  # its own connection from the pool and commits). What this shows is that the
  # reseal ran outside the caller's transaction: its log line says own_txn=true.
  # The helper itself is covered by secrets_commit_test.exs (B-16).
  test "inside the dispatch transaction, the reseal runs outside it", %{project: project} do
    Application.put_env(:ops_center, :boot_token_own_transaction, true)

    log =
      capture_log(fn ->
        # In the sandbox the reseal's own process cannot get the connection
        # this transaction holds, so its read fails (an error, B-34); in
        # production it takes its own pooled connection.
        {:ok, _} =
          Repo.transaction(fn ->
            Secrets.reseal_for_replica(project.slug, "abc123", "server1", "cfg-new")
          end)
      end)

    assert log =~ "Secrets.reseal_for_replica"
    assert log =~ "slug=#{project.slug}"
    assert log =~ "own_txn=true"
    refute log =~ "own_txn=false"
  end

  test "outside a transaction it runs inline and reseals, as before", %{
    project: project,
    token: token
  } do
    Application.put_env(:ops_center, :boot_token_own_transaction, true)

    log =
      capture_log(fn ->
        assert :ok = Secrets.reseal_for_replica(project.slug, "abc123", "server1", nil)
      end)

    assert log =~ "own_txn=false"
    assert {:ok, %{"DEPLOY_KEY_FOO" => "NEW-KEY"}} = Secrets.consume_token(token, "10.0.0.1")
  end

  test "with own transactions off (the test default) it runs inline inside the caller's", %{
    project: project
  } do
    Application.put_env(:ops_center, :boot_token_own_transaction, false)

    log =
      capture_log(fn ->
        Repo.transaction(fn ->
          Secrets.reseal_for_replica(project.slug, "abc123", "server1", nil)
        end)
      end)

    assert log =~ "own_txn=false"
  end

  test "a reseal that fails is an error, not a silent :ok (the restart would read stale secrets)",
       %{
         project: project,
         token: token
       } do
    {:ok, row} =
      :sha256
      |> :crypto.hash(token)
      |> Base.encode16(case: :lower)
      |> VmBootToken.get_by_token_hash(authorize?: false)

    {:ok, _} =
      VmBootToken.reseal(row, %{sealed_bundle: "not-a-sealed-bundle"}, authorize?: false)

    log =
      capture_log(fn ->
        assert {:error, {:reseal_failed, _}} =
                 Secrets.reseal_for_replica(project.slug, "abc123", "server1", nil)
      end)

    assert log =~ "[error]"
    assert log =~ "Secrets.reseal_for_replica"
  end
end

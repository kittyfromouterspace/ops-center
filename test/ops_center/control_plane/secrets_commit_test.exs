defmodule OpsCenter.ControlPlane.SecretsCommitTest do
  # B-16: the reconciler's dispatch holds one transaction across the whole
  # actuation, Fusebox RPC included. A boot token inserted inside it is
  # invisible to the VM's bundle fetch until the RPC returns. The insert must
  # commit on its own.
  use OpsCenter.DataCase, async: true

  alias OpsCenter.ControlPlane.Secrets
  alias OpsCenter.Repo

  describe "outside_transaction/2" do
    test "inside a transaction, enabled: runs in another process, outside any transaction" do
      me = self()

      {:ok, {pid, in_txn?}} =
        Repo.transaction(fn ->
          assert Repo.in_transaction?()
          Secrets.outside_transaction(fn -> {self(), Repo.in_transaction?()} end, true)
        end)

      refute pid == me
      refute in_txn?
    end

    test "the spawned process keeps the caller's dynamic repo (control-plane pool)" do
      {:ok, repo} =
        Repo.transaction(fn ->
          Secrets.outside_transaction(fn -> Repo.get_dynamic_repo() end, true)
        end)

      assert repo == Repo.get_dynamic_repo()
    end

    test "a raise inside the function returns an error; the caller is not linked and lives" do
      Process.flag(:trap_exit, false)

      {:ok, result} =
        Repo.transaction(fn ->
          Secrets.outside_transaction(fn -> raise "insert blew up" end, true)
        end)

      assert {:error, {:boot_token_insert, _reason}} = result
      assert Process.alive?(self())
    end

    test "a function slower than the timeout is stopped and returns :timeout" do
      parent = self()

      {:ok, result} =
        Repo.transaction(fn ->
          Secrets.outside_transaction(
            fn ->
              send(parent, {:worker, self()})
              Process.sleep(5_000)
            end,
            true,
            50
          )
        end)

      assert result == {:error, :timeout}
      assert_received {:worker, worker}
      refute Process.alive?(worker)
    end

    test "not in a transaction: runs inline" do
      refute Repo.in_transaction?()
      assert Secrets.outside_transaction(fn -> self() end, true) == self()
    end

    test "disabled (the SQL sandbox shares one connection): runs inline even in a transaction" do
      me = self()

      {:ok, pid} =
        Repo.transaction(fn -> Secrets.outside_transaction(fn -> self() end, false) end)

      assert pid == me
    end

    test "the function's result and errors come back to the caller" do
      {:ok, result} =
        Repo.transaction(fn -> Secrets.outside_transaction(fn -> {:error, :nope} end, true) end)

      assert result == {:error, :nope}
    end
  end

  test "own transaction is on by default; the test config turns it off" do
    assert Application.get_env(:ops_center, :boot_token_own_transaction) == false
    assert Secrets.boot_token_own_transaction?(nil) == true
  end
end

defmodule OpsCenter.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use OpsCenter.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import OpsCenter.DataCase

      alias OpsCenter.Repo
    end
  end

  setup tags do
    OpsCenter.DataCase.setup_sandbox(tags)
    :ok
  end

  @doc """
  Sets up the sandbox based on the test tags.
  """
  # Kill Recollect's fire-and-forget tasks before the owner goes away, so none
  # is still holding a sandbox connection when the next test checks one out.
  defp stop_recollect_tasks do
    sup = OpsCenter.Test.RecollectTasks

    if Process.whereis(sup) do
      for child <- Task.Supervisor.children(sup) do
        Task.Supervisor.terminate_child(sup, child)
      end
    end

    :ok
  end

  def setup_sandbox(tags) do
    pid = Sandbox.start_owner!(OpsCenter.Repo, shared: not tags[:async])

    on_exit(fn ->
      stop_recollect_tasks()
      Sandbox.stop_owner(pid)
    end)

    reset_backlog_numbers(tags)
  end

  # B-849: `B-NNN` comes from a sequence, and a sequence is NOT rolled back by
  # the sandbox — that non-transactionality is exactly what makes it safe under
  # concurrency in production. Without this reset the sandbox would roll back
  # every backlog row while the counter kept climbing, so "the first ticket in
  # an empty queue" would drift a little further from B-1 on every run.
  #
  # Only for sync tests: async tests share one global sequence, so a reset from
  # one would perturb another. A test that asserts an exact allocated number is
  # asserting global state and belongs in `async: false` regardless.
  defp reset_backlog_numbers(tags) do
    if !tags[:async] do
      OpsCenter.Repo.query!("SELECT setval('backlog_item_number_seq', 1, false)")
    end

    :ok
  end

  @doc """
  A helper that transforms changeset errors into a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end

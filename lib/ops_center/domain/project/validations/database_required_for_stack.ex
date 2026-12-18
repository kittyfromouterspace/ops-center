defmodule OpsCenter.Domain.Project.Validations.DatabaseRequiredForStack do
  @moduledoc """
  A project needs a database unless its stack is database-free
  (`:static`, `:custom` without one) (B-4732).

  `database_name` became nullable for exactly those stacks; every
  stack that boots against a database (phoenix/otp → PostgreSQL,
  laravel/php_plain/nextjs → MariaDB, flask → either) must name one —
  EnvBuilder derives the connection URL from it, and a missing name
  would otherwise surface only as a guest boot failure.
  """

  use Ash.Resource.Validation

  @db_stacks [:phoenix, :otp, :laravel, :php_plain, :nextjs, :flask]

  @impl true
  def validate(changeset, _opts, _context) do
    stack = Ash.Changeset.get_attribute(changeset, :stack) || :phoenix
    database_name = Ash.Changeset.get_attribute(changeset, :database_name)

    if stack in @db_stacks and (is_nil(database_name) or database_name == "") do
      {:error,
       field: :database_name, message: "required for stack #{inspect(stack)} (database-free stacks: :static, :custom)"}
    else
      :ok
    end
  end
end

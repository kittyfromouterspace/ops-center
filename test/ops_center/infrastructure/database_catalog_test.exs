defmodule OpsCenter.Infrastructure.DatabaseCatalogTest do
  @moduledoc "B-1: the real catalog lookup reads pg_roles and pg_database."
  use OpsCenter.DataCase, async: true

  alias OpsCenter.Infrastructure.DatabaseCatalog

  test "finds the connected role and database, and nothing that is not there" do
    %{rows: [[user, db]]} = OpsCenter.Repo.query!("SELECT current_user, current_database()")

    assert DatabaseCatalog.role_exists?(user)
    refute DatabaseCatalog.role_exists?("no_such_role_b1")
    assert is_binary(DatabaseCatalog.database_owner(db))
    assert DatabaseCatalog.database_owner("no_such_database_b1") == nil
  end
end

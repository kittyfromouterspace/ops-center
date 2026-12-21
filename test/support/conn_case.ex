defmodule OpsCenterWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use OpsCenterWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      use OpsCenterWeb, :verified_routes

      import OpsCenterWeb.ConnCase
      import Phoenix.ConnTest
      import Plug.Conn
      # The default endpoint for testing
      @endpoint OpsCenterWeb.Endpoint

      # Import conveniences for testing with connections
    end
  end

  setup tags do
    OpsCenter.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc """
  Creates a test user via the factory with the given attributes.
  Defaults to active status.
  """
  def create_user(attrs \\ %{}) do
    OpsCenter.Factory.create!(:user, attrs)
  end

  @doc """
  Creates a test admin user via the factory.
  """
  def create_admin(attrs \\ %{}) do
    OpsCenter.Factory.create!(:admin, attrs)
  end

  @doc """
  Authenticates a connection as the given user by storing them
  in the session the same way AshAuthentication does.
  """
  def log_in_user(conn, user) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
    |> Plug.Conn.put_session(:totp_verified, true)
  end

  @doc """
  B-5106: signs `user` in with TOTP enabled and a fresh TOTP confirmation,
  so step-up guarded events (`OpsCenterWeb.StepUp.guarded/0`) run.
  """
  def log_in_user_confirmed(conn, user) do
    user =
      user
      |> Ash.Changeset.for_update(:enable_totp, %{totp_secret: NimbleTOTP.secret()}, authorize?: false)
      |> Ash.update!(authorize?: false)

    conn
    |> log_in_user(user)
    |> Plug.Conn.put_session(:totp_verified_at, System.os_time(:second))
  end
end

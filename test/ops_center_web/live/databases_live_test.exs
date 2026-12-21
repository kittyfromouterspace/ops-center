defmodule OpsCenterWeb.DatabasesLiveTest do
  # Datastores across engines: every card names its engine, and a filter
  # narrows the list to one engine.
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Database
  alias OpsCenter.Factory

  setup do
    {:ok, _} = Database.create(%{name: "ledger_pg", status: :online}, authorize?: false)

    {:ok, _} =
      Database.upsert_from_mariadb(
        %{
          name: "space",
          engine: :mysql,
          status: :online,
          size_mb: 12,
          replication_lag_seconds: 0
        },
        authorize?: false
      )

    {:ok, _} =
      Database.upsert_from_redis(
        %{
          name: "space",
          status: :online,
          connection_count: 2,
          metadata: %{"instance" => "shared"}
        },
        authorize?: false
      )

    :ok
  end

  test "every datastore carries its engine tag", %{conn: conn} do
    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/databases")

    assert has_element?(view, "[data-engine='postgresql']", "ledger_pg")
    assert has_element?(view, "[data-engine='mysql']", "space")
    assert has_element?(view, "[data-engine='redis']", "space")
    assert has_element?(view, "[data-engine='mysql'] .engine-tag", "MySQL")
    assert has_element?(view, "[data-engine='redis'] .engine-tag", "Redis")
    assert has_element?(view, "[data-engine='postgresql'] .engine-tag", "PostgreSQL")
  end

  test "the engine filter narrows the list, with counts", %{conn: conn} do
    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/databases")

    assert has_element?(view, "[phx-value-engine='redis']", "Redis (1)")

    view |> element("[phx-value-engine='redis']") |> render_click()
    assert has_element?(view, "[data-engine='redis']")
    refute has_element?(view, "[data-engine='mysql']")
    refute has_element?(view, "[data-engine='postgresql']")

    view |> element("[phx-value-engine='all']") |> render_click()
    assert has_element?(view, "[data-engine='mysql']")
  end

  test "a Redis row shows the shared instance instead of a size", %{conn: conn} do
    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/databases")
    assert has_element?(view, "[data-engine='redis']", "shared instance")
  end

  test "the detail page names the engine and offers PostgreSQL tabs only for PostgreSQL", %{
    conn: conn
  } do
    conn = log_in_user(conn, Factory.create!(:admin))
    [mysql] = Database |> Ash.read!(authorize?: false) |> Enum.filter(&(&1.engine == :mysql))
    [pg] = Database |> Ash.read!(authorize?: false) |> Enum.filter(&(&1.name == "ledger_pg"))

    {:ok, view, html} = live(conn, ~p"/databases/#{mysql.id}")
    assert html =~ "MySQL"
    refute has_element?(view, "[phx-value-tab='connections']")
    refute has_element?(view, "[phx-value-tab='tables']")

    {:ok, view, _html} = live(conn, ~p"/databases/#{pg.id}")
    assert has_element?(view, "[phx-value-tab='connections']")
  end
end

defmodule OpsCenterWeb.DatabasesLiveTest do
  # Datastores across engines: every card names its engine, and a filter
  # narrows the list to one engine.
  use OpsCenterWeb.ConnCase

  import Phoenix.LiveViewTest

  alias OpsCenter.Domain.Database
  alias OpsCenter.Factory

  setup do
    {:ok, _} = Database.create(%{name: "ledger_pg", status: :online}, authorize?: false)
    # B-5395: a mission's database is one OpsCenter manages.
    Factory.create!(:project, %{slug: "ledger", database_name: "ledger_pg"})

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

  describe "B-5395: only the databases OpsCenter manages, unless asked" do
    setup do
      {:ok, _} =
        Database.create(%{name: "someone_elses_copy", status: :online}, authorize?: false)

      own = OpsCenter.Repo.config()[:database]
      {:ok, _} = Database.create(%{name: own, status: :online}, authorize?: false)
      %{own: own}
    end

    test "a PostgreSQL database of no mission is not listed at first", %{conn: conn, own: own} do
      {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/databases")

      assert has_element?(view, "[data-engine='postgresql']", "ledger_pg")
      # OpsCenter's own database is one it manages.
      assert has_element?(view, "[data-engine='postgresql']", own)
      refute has_element?(view, "[data-engine='postgresql']", "someone_elses_copy")
      # The counts are of what is listed.
      assert has_element?(view, "[phx-value-engine='all']", "All (4)")
      assert has_element?(view, "[phx-value-engine='postgresql']", "PostgreSQL (2)")
    end

    test "the others are one click away, and can be hidden again", %{conn: conn} do
      {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/databases")

      assert has_element?(view, "#databases-toggle-other", "Show other databases (1)")
      view |> element("#databases-toggle-other") |> render_click()

      assert has_element?(view, "[data-engine='postgresql']", "someone_elses_copy")
      assert has_element?(view, "[phx-value-engine='all']", "All (5)")

      assert has_element?(view, "#databases-toggle-other", "Hide other databases")
      view |> element("#databases-toggle-other") |> render_click()
      refute has_element?(view, "[data-engine='postgresql']", "someone_elses_copy")
    end
  end

  test "with only other people's databases the page is empty, with the toggle", %{conn: conn} do
    for db <- Ash.read!(Database, authorize?: false), do: Ash.destroy!(db, authorize?: false)
    {:ok, _} = Database.create(%{name: "someone_elses_copy", status: :online}, authorize?: false)

    {:ok, view, _html} = conn |> log_in_user(Factory.create!(:admin)) |> live(~p"/databases")

    assert has_element?(view, "#databases-empty")
    assert has_element?(view, "#databases-toggle-other", "Show other databases (1)")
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
